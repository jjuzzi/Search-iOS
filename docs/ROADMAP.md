# Search refinement priorities — December 31, 2026

Search's defining advantage is its quiet, thumb-first interface. Existing site settings include dark page, desktop version, text zoom, ad blocking and element hiding; the tab screen already supports list and card layouts, history, pins and recently closed tabs. Don't duplicate those features.

## In this pass
Individual extension site grants/revocation; reload this tab or all tabs; reliable download start callback and explicit restart/discard state; retain a direct download's source tab; stale-image validation and private-address guard. Keep private history isolated; verify actual local downloads and image extraction with simulator fixtures.

## Next opportunities, ranked
1. **Spaces / tab groups.** Local named workspaces for regular tabs, easy Move to Space, switch quickly from the tab sheet, and restore the last selected Space. Preserve existing pins and history; private tabs never enter saved groups. Evaluate two mockups before changing tab navigation. Reference: [Orion tab groups](https://help.kagi.com/orion/features/tab-groups.html), [Safari tab groups](https://support.apple.com/guide/iphone/iph3028ebf68/ios).
2. **Per-site compatibility and recovery.** One reversible “Fix this site” path, with selective Shield/Dusk/desktop and extension diagnostics already grounded in existing settings. Avoid globally disabling protection. Clearly describe changes, allow reset/undo, and check a broken-page fixture.
3. **Read later / offline pages and full-page PDF.** Use native print/share and locally saved reading-mode snapshots, explicit save, searchable collection, clear size/storage information. Never silently save private pages.
4. **Download destination preference.** Offer user-chosen Files location or current local default. Security-scoped bookmark lifecycle must be validated, handle revoked location and collisions; always preserve private-history semantics. Reference: [Safari downloads settings](https://support.apple.com/guide/iphone/customize-your-safari-settings-iphb3100d149/ios).
5. **Extension compatibility and browsing performance.** Prioritize measurable native fixtures (permission scope, startup, content injection, rule removal, tab memory under repeated switches) and specific extension releases instead of universal compatibility claims. Dark Reader's previous timeout does not prove it works; native Dark Page is already present. Reference: [Orion extension support limitations](https://help.kagi.com/orion/browser-extensions/ios-ipados-extensions.html).

Avoid adding menus or chrome merely to advertise features. Keep default experience unchanged; present high-frequency actions where users already touch.
