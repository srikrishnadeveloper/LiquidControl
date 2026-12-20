import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show kIsWeb, visibleForTesting;

/// PowerShell uses -1 as a per-method batch failure sentinel, while successful
/// values are converted to unsigned uint32 integers. Keep only plausible uint32
/// results so a transport failure can never be parsed as hardware telemetry.
@visibleForTesting
Map<String, int> sanitizeWmiBatchResults(Map<String, dynamic> results) {
  final sanitized = <String, int>{};
  for (final entry in results.entries) {
    final raw = entry.value;
    final value = raw is num ? raw.toInt() : null;
    if (value != null && value >= 0 && value <= 0xFFFFFFFF) {
      sanitized[entry.key] = value;
    }
  }
  return sanitized;
}

/// Low-level WMI communication service using a persistent PowerShell process.
///
/// Single process handles ALL reads and writes to CLEVO_GET WMI class,
/// plus battery data queries.
///
/// CRITICAL FIX: Uses `Invoke-WmiMethod` for reads (not `$instance.InvokeMethod`
/// which silently fails on this hardware returning garbage data).
/// Uses `$instance.PSBase.InvokeMethod` for writes (with input params).
class WmiService {
  /// Explicit compile-time review mode for demos and documentation captures.
  /// Production builds leave this false and continue using the real WMI bridge.
  static const bool isDemoMode = bool.fromEnvironment('LIQUID_DEMO');

  bool _initialized = false;
  bool _available = false;
  bool _ready = false;
  String _lastError = '';
  int _reconnectCount = 0;
  static const _maxReconnects = 3;

  Process? _process;

  // Response handling
  Completer<Map<String, dynamic>>? _pendingResponse;
  int? _pendingSeq;
  static const _responseTimeout = Duration(seconds: 8);
  Future<void> _commandQueue = Future<void>.value();

  // Stats
  int _totalReads = 0;
  int _totalWrites = 0;
  int _totalErrors = 0;
  DateTime? _lastSuccessfulRead;

  bool get isAvailable => _available;
  bool get isReady => _ready;
  String get lastError => _lastError;
  int get reconnectCount => _reconnectCount;
  int get totalReads => _totalReads;
  int get totalWrites => _totalWrites;
  int get totalErrors => _totalErrors;
  DateTime? get lastSuccessfulRead => _lastSuccessfulRead;

  /// Check script: verifies CLEVO_GET class (or any Clevo equivalent) exists and lists its methods.
  static const _checkScript = r'''
try {
    $className = "CLEVO_GET"
    $w = Get-WmiObject -Namespace root\WMI -Class $className -ErrorAction SilentlyContinue
    if (-not $w) {
        # Search dynamically for any other WMI class containing Clevo/CLEVO
        $allClevo = Get-WmiObject -Namespace root\WMI -List | Where-Object { $_.Name -like "*CLEVO*" -or $_.Name -like "*Clevo*" }
        if ($allClevo) {
            $className = $allClevo[0].Name
        } else {
            throw "No Clevo WMI class found in root\WMI."
        }
    }
    $methods = ([wmiclass]"root\WMI:$className").Methods
    $names = ($methods | ForEach-Object { $_.Name }) -join ','
    Write-Output "HWREADY:$names"
} catch {
    Write-Output "HWFAIL:$($_.Exception.Message)"
}
''';

  /// Persistent command server.
  ///
  /// Protocol:
  ///   READ:seq:MethodName          -> {"seq":N,"ok":true,"method":"...","data":uint32}
  ///   WRITE:seq:MethodName:uint32  -> {"seq":N,"ok":true,"method":"...","wrote":true}
  ///   BATCH:seq:Method1,Method2,.. -> {"seq":N,"ok":true,"results":{...}}
  ///   BATTERY:seq                  -> {"seq":N,"ok":true,"battery":{...}}
  ///   PING:seq                     -> {"seq":N,"ok":true,"pong":true}
  ///
  /// CRITICAL: READ and BATCH use Invoke-WmiMethod (the cmdlet), NOT
  /// $instance.InvokeMethod() which fails on no-input-param methods.
  /// WRITE uses $instance.PSBase.InvokeMethod() with input parameters.
  static const _cmdScript = r'''
$ErrorActionPreference = 'Continue'
$instance = $null
$className = "CLEVO_GET"
try {
    $instance = Get-WmiObject -Namespace root\WMI -Class $className -ErrorAction SilentlyContinue
    if (-not $instance) {
        $allClevo = Get-WmiObject -Namespace root\WMI -List | Where-Object { $_.Name -like "*CLEVO*" -or $_.Name -like "*Clevo*" }
        if ($allClevo) {
            $className = $allClevo[0].Name
            $instance = Get-WmiObject -Namespace root\WMI -Class $className -ErrorAction Stop
        } else {
            throw "No Clevo WMI class found in root\WMI."
        }
    }
} catch {
    $err = @{seq=0; ok=$false; error=$_.Exception.Message} | ConvertTo-Json -Compress
    [Console]::Out.WriteLine($err)
    [Console]::Out.Flush()
    exit 1
}
$wmiClass = [wmiclass]"root\WMI:$className"

foreach ($line in $input) {
    $cmd = $line.Trim()
    if ($cmd -eq '') { continue }

    try {
        $parts = $cmd.Split(':', 4)
        $verb = $parts[0]
        $seq = 0
        if ($parts.Length -ge 2) { $seq = [int]$parts[1] }

        if ($verb -eq 'PING') {
            $resp = @{seq=$seq; ok=$true; pong=$true} | ConvertTo-Json -Compress
            [Console]::Out.WriteLine($resp)
            [Console]::Out.Flush()
        }
        elseif ($verb -eq 'READ') {
            $methodName = $parts[2]
            $r = Invoke-WmiMethod -InputObject $instance -Name $methodName
            $val = [long][uint32]$r.Data
            $resp = @{seq=$seq; ok=$true; method=$methodName; data=$val} | ConvertTo-Json -Compress
            [Console]::Out.WriteLine($resp)
            [Console]::Out.Flush()
        }
        elseif ($verb -eq 'WRITE') {
            $methodName = $parts[2]
            [uint32]$data = [uint32]$parts[3]
            $writeOk = $false
            $writeError = ''
            try {
                $inP = $wmiClass.GetMethodParameters($methodName)
                if ($inP -and $inP.Properties['Data']) {
                    $inP['Data'] = $data
                    $instance.PSBase.InvokeMethod($methodName, $inP, $null) | Out-Null
                } else {
                    $instance.$methodName($data) | Out-Null
                }
                $writeOk = $true
            } catch {
                $writeError = $_.Exception.Message
                try {
                    $instance.$methodName($data) | Out-Null
                    $writeOk = $true
                    $writeError = ''
                } catch {
                    if ($writeError) { $writeError = "$writeError; $($_.Exception.Message)" } else { $writeError = $_.Exception.Message }
                }
            }
            if ($writeOk) {
                $resp = @{seq=$seq; ok=$true; method=$methodName; wrote=$true} | ConvertTo-Json -Compress
            } else {
                $resp = @{seq=$seq; ok=$false; method=$methodName; wrote=$false; error=$writeError} | ConvertTo-Json -Compress
            }
            [Console]::Out.WriteLine($resp)
            [Console]::Out.Flush()
        }
        elseif ($verb -eq 'BATCH') {
            $methods = $parts[2].Split(',')
            $results = @{}
            foreach ($m in $methods) {
                $m = $m.Trim()
                if ($m -eq '') { continue }
                try {
                    $r = Invoke-WmiMethod -InputObject $instance -Name $m
                    $results[$m] = [long][uint32]$r.Data
                } catch {
                    $results[$m] = -1
                }
            }
            $resp = @{seq=$seq; ok=$true; results=$results} | ConvertTo-Json -Compress
            [Console]::Out.WriteLine($resp)
            [Console]::Out.Flush()
        }
        elseif ($verb -eq 'BATTERY') {
            $bat = @{}
            try {
                $w32 = Get-WmiObject Win32_Battery -ErrorAction SilentlyContinue
                if ($w32) {
                    $bat['estimatedChargePercent'] = [int]$w32.EstimatedChargeRemaining
                    $bat['batteryStatus'] = [int]$w32.BatteryStatus
                    $bat['availability'] = [int]$w32.Availability
                    if ($w32.DesignVoltage) { $bat['designVoltage'] = [int]$w32.DesignVoltage }
                    $bat['name'] = [string]$w32.Name
                    $bat['chemistry'] = [int]$w32.Chemistry
                    $bat['status'] = [string]$w32.Status
                }
            } catch {}
            try {
                $bs = Get-WmiObject -Namespace root\WMI -Class BatteryStatus -ErrorAction SilentlyContinue
                if ($bs) {
                    $bat['charging'] = [bool]$bs.Charging
                    $bat['discharging'] = [bool]$bs.Discharging
                    $bat['powerOnline'] = [bool]$bs.PowerOnline
                    $bat['critical'] = [bool]$bs.Critical
                    $bat['remainingCapacityMWh'] = [int]$bs.RemainingCapacity
                    $bat['voltageMV'] = [int]$bs.Voltage
                    $bat['chargeRateMW'] = [int]$bs.ChargeRate
                    $bat['dischargeRateMW'] = [int]$bs.DischargeRate
                }
            } catch {}
            try {
                $bfc = Get-WmiObject -Namespace root\WMI -Class BatteryFullChargedCapacity -ErrorAction SilentlyContinue
                if ($bfc) {
                    $bat['fullChargedCapacityMWh'] = [int]$bfc.FullChargedCapacity
                }
            } catch {}
            try {
                $bsd = Get-WmiObject -Namespace root\WMI -Class BatteryStaticData -ErrorAction SilentlyContinue
                if ($bsd) {
                    $bat['designedCapacityMWh'] = [int]$bsd.DesignedCapacity
                    $bat['deviceName'] = [string]$bsd.DeviceName
                    $bat['manufactureName'] = [string]$bsd.ManufactureName
                    $bat['serialNumber'] = [string]$bsd.SerialNumber
                    $bat['uniqueID'] = [string]$bsd.UniqueID
                    $bat['technology'] = [int]$bsd.Technology
                }
            } catch {}
            try {
                $bcc = Get-WmiObject -Namespace root\WMI -Class BatteryCycleCount -ErrorAction SilentlyContinue
                if ($bcc) {
                    $bat['cycleCount'] = [int]$bcc.CycleCount
                }
            } catch {}
            $resp = @{seq=$seq; ok=$true; battery=$bat} | ConvertTo-Json -Compress
            [Console]::Out.WriteLine($resp)
            [Console]::Out.Flush()
        }
        else {
            $resp = @{seq=$seq; ok=$false; error="Unknown verb: $verb"} | ConvertTo-Json -Compress
            [Console]::Out.WriteLine($resp)
            [Console]::Out.Flush()
        }
    } catch {
        $resp = @{seq=0; ok=$false; error=$_.Exception.Message} | ConvertTo-Json -Compress
        [Console]::Out.WriteLine($resp)
        [Console]::Out.Flush()
    }
}
''';

  /// List of available WMI methods (populated by check script).
  List<String> _availableMethods = [];
  List<String> get availableMethods => List.unmodifiable(_availableMethods);

  int _seqCounter = 0;
  int _demoDuty = 52;
  bool _demoManualControl = false;
  int _demoPerformanceMode = 0;
  static final RegExp _methodNamePattern = RegExp(r'^[A-Za-z_][A-Za-z0-9_]*$');

  static bool _isValidMethodName(String method) =>
      _methodNamePattern.hasMatch(method) && method.length <= 100;

  /// PowerShell expects -EncodedCommand as UTF-16LE base64. Encoding scripts
  /// directly avoids predictable temp-file script execution on multi-user hosts.
  static String _encodedPowerShell(String script) {
    final bytes = <int>[];
    for (final unit in script.codeUnits) {
      bytes.add(unit & 0xff);
      bytes.add((unit >> 8) & 0xff);
    }
    return base64Encode(bytes);
  }

  /// Initialize: check WMI, start command process.
  Future<bool> initialize() async {
    if (_initialized) return _available;
    _initialized = true;

    if (isDemoMode) {
      _available = true;
      _ready = true;
      _availableMethods = [
        'Fan1Info',
        'Fan2Info',
        'GetFan12RPM',
        'GetCPUFANDuty',
        'GetVGA1FANDuty',
        'GetFANCount',
        'GetFanStatus',
        'GetCPUFANControl',
        'GetCPUPerformance',
      ];
      return true;
    }

    if (kIsWeb || !Platform.isWindows) {
      _available = false;
      _lastError =
          'Windows Clevo WMI is required. Build with --dart-define=LIQUID_DEMO=true for interface review.';
      return false;
    }

    return _startProcess();
  }

  /// Internal: start (or restart) the PowerShell process.
  Future<bool> _startProcess() async {
    try {
      // Run check script directly without writing executable PowerShell to
      // predictable temporary filenames.
      final checkResult =
          await Process.run('powershell', [
            '-NoProfile',
            '-NoLogo',
            '-ExecutionPolicy',
            'Bypass',
            '-EncodedCommand',
            _encodedPowerShell(_checkScript),
          ]).timeout(
            const Duration(seconds: 15),
            onTimeout: () {
              return ProcessResult(0, 1, 'HWTIMEOUT', '');
            },
          );

      final checkOutput = checkResult.stdout.toString().trim();

      if (!checkOutput.startsWith('HWREADY')) {
        _available = false;
        _lastError = checkOutput.isEmpty
            ? 'WMI check failed (exit ${checkResult.exitCode})'
            : checkOutput;
        return false;
      }

      // Parse available methods from HWREADY:method1,method2,...
      if (checkOutput.contains(':')) {
        final methodsStr = checkOutput.substring(checkOutput.indexOf(':') + 1);
        _availableMethods = methodsStr
            .split(',')
            .where((s) => s.isNotEmpty)
            .toList();
      }

      // Start persistent command process
      _process = await Process.start('powershell', [
        '-NoProfile',
        '-NoLogo',
        '-ExecutionPolicy',
        'Bypass',
        '-EncodedCommand',
        _encodedPowerShell(_cmdScript),
      ]);

      // Listen to stdout for JSON responses
      _process!.stdout
          .transform(const SystemEncoding().decoder)
          .transform(const LineSplitter())
          .listen(_handleResponse);

      // Drain stderr
      _process!.stderr.listen((_) {});

      // Monitor process exit — auto-reconnect
      _process!.exitCode.then((code) {
        _ready = false;
        if (_available && _reconnectCount < _maxReconnects) {
          _reconnectCount++;
          _lastError =
              'Process died (code $code), reconnecting (#$_reconnectCount)...';
          Future<void>.delayed(const Duration(seconds: 1), () {
            _initialized = false;
            _startProcess();
          });
        } else {
          _available = false;
          _lastError =
              'Process exited ($code) after $_reconnectCount reconnects';
        }
      });

      // Wait for PS to initialize WMI
      await Future<void>.delayed(const Duration(milliseconds: 600));

      // Verify with a ping
      final ping = await _sendRaw('PING:${++_seqCounter}');
      if (ping == null || ping['ok'] != true) {
        _available = false;
        _lastError = 'Ping failed after process start';
        return false;
      }

      _available = true;
      _ready = true;
      _reconnectCount = 0;
      return true;
    } catch (e) {
      _available = false;
      _lastError = e.toString();
      _process?.kill();
      _process = null;
      return false;
    }
  }

  /// Handle a JSON response line from PowerShell stdout.
  void _handleResponse(String line) {
    if (line.trim().isEmpty) return;
    try {
      final json = jsonDecode(line) as Map<String, dynamic>;
      if (_pendingResponse != null &&
          !_pendingResponse!.isCompleted &&
          json['seq'] == _pendingSeq) {
        _pendingResponse!.complete(json);
      }
    } catch (_) {
      // Ignore non-JSON output (PS startup noise, etc.)
    }
  }

  /// Serialize command access to the single persistent PowerShell process.
  /// Without this queue, a fan write requested while a sensor batch was in
  /// flight was silently dropped because only one response waiter could exist.
  Future<Map<String, dynamic>?> _sendRaw(String cmd) {
    final operation = _commandQueue.then((_) => _sendRawExclusive(cmd));
    _commandQueue = operation.then((_) {}, onError: (_) {});
    return operation;
  }

  /// Send a raw command string and wait for its matching JSON response.
  Future<Map<String, dynamic>?> _sendRawExclusive(String cmd) async {
    if (_process == null) return null;

    final pending = Completer<Map<String, dynamic>>();
    _pendingResponse = pending;
    final parts = cmd.split(':');
    _pendingSeq = parts.length > 1 ? int.tryParse(parts[1]) : null;

    try {
      _process!.stdin.writeln(cmd);
      await _process!.stdin.flush();

      final result = await pending.future.timeout(
        _responseTimeout,
        onTimeout: () {
          _totalErrors++;
          return <String, dynamic>{'ok': false, 'error': 'Timeout'};
        },
      );
      return result;
    } catch (e) {
      _totalErrors++;
      return null;
    } finally {
      if (identical(_pendingResponse, pending)) {
        _pendingResponse = null;
        _pendingSeq = null;
      }
    }
  }

  /// Read a single WMI method. Returns the uint32 data value, or null on error.
  Future<int?> read(String method) async {
    if (!_ready || !_isValidMethodName(method)) return null;
    final seq = ++_seqCounter;
    final resp = await _sendRaw('READ:$seq:$method');
    if (resp == null || resp['ok'] != true) {
      _totalErrors++;
      return null;
    }
    _totalReads++;
    _lastSuccessfulRead = DateTime.now();
    return (resp['data'] as num?)?.toInt();
  }

  /// Write a WMI method with uint32 data. Returns true on success.
  Future<bool> write(String method, int data) async {
    if (!_ready ||
        !_isValidMethodName(method) ||
        data < 0 ||
        data > 0xFFFFFFFF) {
      return false;
    }
    if (isDemoMode) {
      if (method == 'SetFanDuty') _demoDuty = data.clamp(0, 100);
      if (method == 'SetFanAutoDuty') _demoManualControl = data == 1;
      if (method == 'SetCPUPerformance') {
        _demoPerformanceMode = data.clamp(0, 2);
      }
      _totalWrites++;
      _lastSuccessfulRead = DateTime.now();
      return true;
    }
    final seq = ++_seqCounter;
    final resp = await _sendRaw('WRITE:$seq:$method:$data');
    if (resp == null || resp['ok'] != true) {
      _totalErrors++;
      return false;
    }
    _totalWrites++;
    return true;
  }

  /// Batch read multiple WMI methods in a single round-trip.
  Future<Map<String, int>?> batchRead(List<String> methods) async {
    if (isDemoMode && _ready && _available && methods.isNotEmpty) {
      _totalReads += methods.length;
      _lastSuccessfulRead = DateTime.now();
      final seconds = DateTime.now().millisecondsSinceEpoch / 1000;
      final slowWave = math.sin(seconds / 9);
      final fastWave = math.sin(seconds / 2.7);
      final duty = _demoManualControl
          ? _demoDuty
          : (52 + slowWave * 4).round().clamp(30, 70);
      final coolingDelta = (duty - 52) * 0.055;
      final cpuTemp = (58 + slowWave * 2 - coolingDelta).round().clamp(35, 95);
      final gpuTemp = (54 + math.cos(seconds / 10) * 1.7 - coolingDelta * 0.8)
          .round()
          .clamp(35, 95);
      final fan1Duty = duty.clamp(0, 100);
      final fan2Duty = (duty - 4 + fastWave).round().clamp(20, 100);
      final fan1RpmUnits = ((fan1Duty * 46 + fastWave * 90) / 16).round().clamp(
        0,
        500,
      );
      final fan2RpmUnits = ((fan2Duty * 45 + slowWave * 80) / 16).round().clamp(
        0,
        500,
      );
      final fan1Raw = (cpuTemp << 16) | (fan1Duty << 8) | 100;
      final fan2Raw = (gpuTemp << 16) | (fan2Duty << 8) | 100;
      final rpmRaw = (fan1RpmUnits << 16) | fan2RpmUnits;
      // Keep review telemetry believable: real WMI round trips are measurable,
      // so simulated reads include a small variable latency as well.
      await Future<void>.delayed(
        Duration(milliseconds: 10 + ((fastWave + 1) * 5).round()),
      );
      return {
        'Fan1Info': fan1Raw,
        'Fan2Info': fan2Raw,
        'GetFan12RPM': rpmRaw,
        'GetCPUFANDuty': fan1Duty,
        'GetVGA1FANDuty': fan2Duty,
        'GetFANCount': 2,
        'GetFanStatus': 1,
        'GetCPUFANControl': _demoManualControl ? 1 : 0,
        'GetCPUPerformance': _demoPerformanceMode,
      };
    }
    if (!_ready ||
        methods.isEmpty ||
        methods.length > 100 ||
        !methods.every(_isValidMethodName)) {
      return null;
    }
    final seq = ++_seqCounter;
    final methodStr = methods.join(',');
    final resp = await _sendRaw('BATCH:$seq:$methodStr');
    if (resp == null || resp['ok'] != true) {
      _totalErrors++;
      return null;
    }
    _totalReads += methods.length;
    _lastSuccessfulRead = DateTime.now();

    final results = resp['results'] as Map<String, dynamic>?;
    if (results == null) return null;

    return sanitizeWmiBatchResults(results);
  }

  /// Read battery data from multiple WMI classes in one round-trip.
  Future<Map<String, dynamic>?> readBattery() async {
    if (isDemoMode && _ready && _available) {
      return {
        'estimatedChargePercent': 76,
        'batteryStatus': 2,
        'availability': 3,
        'name': 'G5 MF Battery',
        'chemistry': 6,
        'status': 'OK',
        'charging': true,
        'discharging': false,
        'powerOnline': true,
        'critical': false,
        'remainingCapacityMWh': 41000,
        'voltageMV': 12600,
        'chargeRateMW': 28500,
        'dischargeRateMW': 0,
        'fullChargedCapacityMWh': 54000,
        'designedCapacityMWh': 62000,
        'deviceName': 'Clevo Li-ion',
        'manufactureName': 'Clevo',
        'serialNumber': 'DEMO',
        'uniqueID': 'DEMO',
        'technology': 1,
        'cycleCount': 214,
      };
    }
    if (!_ready) return null;
    final seq = ++_seqCounter;
    final resp = await _sendRaw('BATTERY:$seq');
    if (resp == null || resp['ok'] != true) {
      _totalErrors++;
      return null;
    }
    _totalReads++;
    _lastSuccessfulRead = DateTime.now();
    return resp['battery'] as Map<String, dynamic>?;
  }

  /// Ping: verify the process is alive and responsive.
  Future<bool> ping() async {
    final seq = ++_seqCounter;
    final resp = await _sendRaw('PING:$seq');
    return resp != null && resp['ok'] == true;
  }

  /// Clean up: kill process, delete temp scripts.
  void dispose() {
    _ready = false;
    _available = false;

    try {
      _process?.kill();
    } catch (_) {}
    _process = null;
  }
}
