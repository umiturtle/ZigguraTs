# ADR-0021: モバイル（iOS / Android）は後続フェーズへ延期し、薄いシェル + オプトイン重量プラグインで備える

- **Status**: Accepted
- **Date**: 2026-12-03
- **Related**: [`../tasks/archive/M6-21-opt-in-sql-and-mobile-adr.md`](../tasks/archive/M6-21-opt-in-sql-and-mobile-adr.md) /
  [`0008-overlay-embedding-and-c-abi.md`](0008-overlay-embedding-and-c-abi.md) /
  [`../architecture/tauri-feature-gap.md`](../architecture/tauri-feature-gap.md)

## 1. 背景

上流 Tauri v2 は iOS / Android をサポートし、`plugin:sql` / `http` / `updater` / `deep-link` などの
重いプラグインを持つ。ziggurats は Pure Zig（`link_libc = false`）のコアと最小のデフォルトバイナリを
理念とするため、この 2 つをどう扱うかを決める必要がある。

## 2. 決定

### 2.1 モバイルは後続フェーズへ延期する

理由:

1. **ビルド / 署名パイプライン**: iOS は Xcode プロジェクト・プロビジョニングプロファイル・コード署名、
   Android は Gradle・NDK・JNI ブリッジが必要。いずれも `zig build` 1 本で完結する現在の配布モデルの外にあり、
   CI と開発者環境の負担がデスクトップ 3 OS の合計を超える。
2. **イベントループ所有権の逆転**: デスクトップでは Zig がループを回す（`DesktopRuntime.run`）。
   モバイルでは OS（`UIApplicationMain` / Android `Activity`）がループを所有し、アプリはコールバックで
   呼ばれるだけになる。
3. **Android WebView の IPC 差異**: カスタムスキームは `shouldInterceptRequest` で横取りし、
   JS ⇄ ネイティブ通信は `WebMessagePort` / `addJavascriptInterface` を使う。WKWebView / WebView2 /
   WebKitGTK の `ipc://` 経路とは別実装になり、テスト行列が倍増する。

### 2.2 現在のアーキテクチャはモバイル対応可能な形を保つ（肥大化なし）

- **`link_libc = false` のコアライブラリ**: `zts_rpc`・`zts_tauri`・`zts_web` は OS / libc に依存しないため、
  `aarch64-ios` / `aarch64-linux-android` へそのままクロスコンパイルできる。
- **外部から 1 ステップずつ回せるランタイム**: `DesktopRuntime.step(.poll)` と `core.Host` 契約により、
  ループの所有者が OS 側でも、ネイティブのコールバック（`CADisplayLink` / `Choreographer`）から
  1 フレーム分だけ処理を進められる。2.1 の「所有権の逆転」はこの契約で吸収する。
- **薄い Swift / Kotlin シェル + C ABI 境界**: モバイル固有コードは WebView の生成・IPC 転送・ライフサイクル
  通知だけを担う薄いシェルに閉じ込め、Zig とは [ADR-0008](0008-overlay-embedding-and-c-abi.md) と同じ
  C ABI でつなぐ。Zig 側に Objective-C / JNI のコードは入れない。

### 2.3 重量プラグインは厳密にオプトイン

`http`・`updater`・`sql`・`deep-link` は `CorePluginsSchema` / `CorePluginStates` に**含めない**。
アプリが `rpc.merge(.{ App, rpc.Schema(.{ .sql = tauri.SqlCommands }) })` のように明示的に合成し、
状態（例: `tauri.SqlState`）を自分で bind したときだけリンクされる。

- 各プラグインはエンジンを vtable（例: `SqlDriver`）の裏に置き、`zts_tauri` 自体は Pure Zig のまま。
  SQLite などの C 依存はアプリ側（または別モジュール）が持ち込む。
- スコープ（例: `SqlScope`）は既定でフェイルクローズ（`..`・絶対パス・未知スキームを拒否）。
- 使わないアプリのデフォルトバイナリサイズは 0 バイト増（DCE）。

## 3. 結果

- 利点: デフォルトバイナリと CI 行列を小さく保ったまま、モバイル着手時に作り直すコアがない。
- 欠点: 当面モバイルは非対応。重量プラグインは 1 行の合成が必要（上流の `Builder::plugin` に相当）。
- 再検討の条件: デスクトップ 3 OS の機能ギャップが解消し、Swift / Kotlin シェルの CI ランナーを確保できたとき。
