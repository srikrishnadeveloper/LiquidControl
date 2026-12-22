{{flutter_js}}
{{flutter_build_config}}
_flutter.loader.load({
  serviceWorkerSettings: {
    serviceWorkerVersion: {{flutter_service_worker_version}}
  },
  config: {
    // Keep rendering and font fallback self-contained so the static CSP does
    // not need to trust third-party script or font hosts.
    canvasKitBaseUrl: "canvaskit/",
    fontFallbackBaseUrl: "fonts/"
  }
});
