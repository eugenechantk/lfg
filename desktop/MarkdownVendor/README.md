# Bundled Markdown libraries

The Mac transcript uses these files offline. The build copies them into the app.

| Library | Version | Source | License |
| --- | --- | --- | --- |
| Marked | 18.0.3 | https://github.com/markedjs/marked | MIT |
| DOMPurify | 3.4.17 | https://github.com/cure53/DOMPurify | Apache-2.0 or MPL-2.0 |
| highlight.js | 11.12.0 | https://github.com/highlightjs/highlight.js | BSD-3-Clause |

Marked came from the existing local package. The other distributions came from
their pinned npm release archives. License files are included beside each library.

DOMPurify sanitizes every generated reply before insertion. WebKit also uses a
restrictive content policy, no persistent website storage, and native URL routing.
Only the bundled viewer scripts can use the native message bridge.
