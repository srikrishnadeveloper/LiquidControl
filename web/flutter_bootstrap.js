{{flutter_js}}
{{flutter_build_config}}
(function () {
  var boot = document.querySelector("[data-flutter-boot]");
  var stage = boot ? boot.querySelector("[data-boot-stage]") : null;
  var reducedMotion = window.matchMedia && window.matchMedia("(prefers-reduced-motion: reduce)").matches;
  var bootFinished = false;
  var slowTimer = null;

  function setStage(attributeName, fallback) {
    if (!boot || !stage) return;
    stage.textContent = boot.getAttribute("data-" + attributeName) || fallback;
  }

  function failBoot(error) {
    if (boot && stage) {
      boot.setAttribute("data-boot-error", "true");
      stage.textContent = boot.getAttribute("data-error-label") || "The application could not start. Reload to try again.";
    }
    if (error) console.error("Flutter initialization failed", error);
  }

  function finishBoot() {
    if (!boot) return;
    bootFinished = true;
    if (slowTimer) window.clearTimeout(slowTimer);
    window.requestAnimationFrame(function () {
      window.requestAnimationFrame(function () {
        boot.classList.add("boot-hidden");
        window.setTimeout(function () {
          if (boot.parentNode) boot.parentNode.removeChild(boot);
        }, reducedMotion ? 0 : 260);
      });
    });
  }

  setStage("loading-label", "Loading application entrypoint.");

  window.addEventListener("error", function (event) {
    if (bootFinished || !boot || !boot.parentNode) return;
    var target = event.target;
    var source = target && target.src ? String(target.src) : "";
    if (target && target.tagName === "SCRIPT" && source.indexOf("main.dart.js") !== -1) {
      failBoot(new Error("The Flutter entrypoint could not be loaded."));
    }
  }, true);

  slowTimer = window.setTimeout(function () {
    if (bootFinished || !boot || !boot.parentNode || !stage) return;
    boot.setAttribute("data-boot-slow", "true");
    stage.textContent = boot.getAttribute("data-slow-label") || "Startup is taking unusually long. Check the connection or keep waiting.";
  }, 20000);

  var flutterConfig = {
    // Keep rendering and font fallback self-contained so the static CSP does
    // not need to trust third-party script or font hosts.
    canvasKitBaseUrl: "canvaskit/",
    fontFallbackBaseUrl: "fonts/"
  };

  var loadResult;
  try {
    loadResult = _flutter.loader.load({
      serviceWorkerSettings: {
        serviceWorkerVersion: {{flutter_service_worker_version}}
      },
      config: flutterConfig,
      onEntrypointLoaded: async function (engineInitializer) {
        try {
          setStage("engine-label", "Initializing application engine.");
          // The custom-entrypoint contract does not forward load() config
          // automatically, so pass the same self-contained renderer config here.
          var appRunner = await engineInitializer.initializeEngine(flutterConfig);
          setStage("run-label", "Running application.");
          await appRunner.runApp();
          finishBoot();
        } catch (error) {
          failBoot(error);
        }
      }
    });
  } catch (error) {
    failBoot(error);
    throw error;
  }
  if (loadResult && typeof loadResult.catch === "function") {
    loadResult.catch(function (error) {
      failBoot(error);
    });
  }
})();
