# MyMoney iOS と ChatGPT の連携

MCP URL は `https://today-money-mcp.at5tram98.workers.dev/mcp` です。ChatGPT Web の Business ワークスペースで OAuth を使って登録します。この Worker は所有者1人・接続端末1台向けです。

## 接続

1. Cloudflare Worker `today-money-mcp` に、32バイトのランダム値を Base64 URL 形式（パディングなし、43文字）にした値を `DEVICE_TOKEN` シークレットとして登録します。値はパスワード管理アプリなどで保管してください。
2. このブランチの iOS ビルドを既存の MyMoney と同じ Bundle ID・署名で上書きインストールします。MyMoney の「その他 → ChatGPT連携」で同じ端末キーを登録して接続コードを発行します。
3. ChatGPT Web の Business ワークスペースで Developer mode を有効にし、MCP URL を登録します。認証方式は OAuth を選び、認証画面に iPhone の接続コードを入力します。接続コードは10分間有効で、1回使えます。
4. iPhone の「この起動中に連携を許可」をオンにして、MyMoney を前面で開きます。ChatGPT で概要を読み、実際の残高変更を伴わない ACF の試算で接続を確認できます。

Worker を新規にデプロイする場合は、既存のプッシュ通知 Worker と別の `worker/mcp/wrangler.jsonc` を使います。ワークスペース全体への公開は任意です。

```sh
npm ci
npx wrangler deploy --config worker/mcp/wrangler.jsonc
npx wrangler secret put DEVICE_TOKEN --config worker/mcp/wrangler.jsonc
```

端末キーは例えば次のコマンドで生成できます。

```sh
node -e 'console.log(require("node:crypto").randomBytes(32).toString("base64url"))'
```

## 対応範囲

| 機能 | 対応 |
| --- | --- |
| ACF | iOS の計算で予測、指標、リスク、日別内訳、支出予定・大型支出・設定の試算、設定更新、月間予算への反映 |
| 記録の閲覧 | 支出、預金、カード、請求、給与、勤務先、シフト、目標、固定支払い、大型支出、振替、取り込み状況など |
| 記録の編集 | 支出の登録・修正・削除、口座・カード・勤務先の登録／設定変更、銀行残高の記録、カード請求、臨時収入、給与、固定支払い、大型支出、振替、日・月の支出目標の設定、確認待ちのメール取込の反映 |
| iPhoneで操作する機能 | 口座・カード・勤務先の削除、シフトや一部の目標・設定、分割大型支出の金額編集、バックアップ復元、アプリロック、Gmail 認証 |

iPhone のロックやバックグラウンドへの移行で接続を停止します。端末側の既存の保管・復元ポイントを使用し、中継サーバーが永続化するのは OAuth 認証用のハッシュと期限だけです。ChatGPT からの編集には最新のデータの revision が必要です。通信が途中で切れたときは、記録を読み直して結果を確認してください。

「ChatGPTとの接続を解除」は OAuth トークンを無効にし、iPhone の端末キーを消去します。端末キーをローテーションする場合は、Cloudflare のシークレットも更新してください。
