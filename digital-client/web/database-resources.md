# Browser database runtime

Pinned together with `pubspec.lock`: Drift 2.35.4 and sqlite3 3.9.1 (MIT).
Both distributed assets come from the same official Drift release:
https://github.com/simolus3/drift/releases/tag/drift-2.35.4

| File | SHA-256 |
| --- | --- |
| drift_worker.js | 48C950CD8E3BC3CDDB34816C860E228BE8832BEF07A297C27E9907C057FF8162 |
| sqlite3.wasm | E7451780E78C56FF864FE9317A0FBCD6AEB2E8DE3BEBA7F5EFD963202F7EC3D9 |

Serve WASM as `application/wasm`. The project web launcher sets COOP `same-origin`
and COEP `credentialless` (the existing Live2D core is a public cross-origin script).
Browser persistence uses Drift's selected OPFS/shared
IndexedDB implementation. Unsafe IndexedDB mode is read-only; in-memory fallback
is reported as temporary storage, never as successful persistence.

SQLite is public domain: https://sqlite.org/copyright.html
Drift license: https://github.com/simolus3/drift/blob/drift-2.35.4/LICENSE
