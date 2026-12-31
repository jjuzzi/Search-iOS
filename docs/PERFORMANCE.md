# Search performance verification

## Workload
Use the exact same iPhone simulator runtime and local fixture across versions. Measure seven warm local navigations per mode (no extension, then deterministic local DNR blocker), wall time from navigation to final document, and DOMContentLoaded timing. Exercise four loaded tabs, 25 model-selection operations, repeated preparation, then close and verify two address observers per tab during life and zero after close. Retain full existing permission, private, download, link and image assertions.

## Known code-level finding
Before: Browser.prepare added two address subscriptions to its browser-wide bag every time a tab was prepared; the bag retained subscriptions after closure. After: per-tab ownership and explicit release on close. Browser-wide subscriptions remain only for Dusk and focused tab. Snapshot JPEG disk work is serialized, avoiding concurrent encoders and late writes after tab deletion. No device memory or duration improvement is claimed until measured.

## Interpretation
CI logs contain PERF lines. Local warm navigation p50/p90 and model selection duration are reproducible reference metrics; they are not actual Internet speed, screen frame time, battery use or WebKit total process memory. Compare only like-for-like runs; collect iPhone Instruments evidence before making claims about device speed or thermal behavior. Never change privacy or functionality to improve a benchmark.
