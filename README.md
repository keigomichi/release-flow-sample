# release-flow-sample

[docs/store-release-flow.md](docs/store-release-flow.md) の store 申請フローが workflow として成立するかを試すための repo。
ストア・GCP・Slack への処理は `[pseudo]` の echo で、WIF は `.github/actions/pseudo-wif` が OIDC トークンの claim を pool の条件で評価して代わりにする。

## フロー

1. `create-release-pr`（main から dispatch）: `release-X.Y.Z` / `hotfix-X.Y.Z` を作り、pubspec の bump を含む main への PR を開く
2. PR を Approve
3. `create-tag`（main から dispatch、PR 番号）: open・同じ repo（hotfix で変更）・`reviewDecision=APPROVED`・head への Approve 数（`vars.REQUIRED_APPROVALS`、既定 3）を確かめ、head にタグ `X.Y.Z-N` を API で作る
4. `deploy-store`（タグの push）: `setup` → `build-{ios,android}`（`build/store_app`）→ `publish-{ios,android}`（`store`、承認）→ `update-monitoring-alerts`。job はすべて deploy-store.yml に直接書き、タグ時点の定義で動く

pool は `deploy-store.yml@refs/tags/X.Y.Z-N` の job で、environment が合うときだけ通す。定義はタグ（= create-tag が Approve を確かめた head）のものが使われる。

`demo-wif-from-branch` はタグ以外からは environment にも pool にも入れないことを示すためのもので、失敗するのが期待どおり。

## セットアップ

1. タグ付け用の GitHub App を作り、この repo だけに install する（Repository permissions: Contents と Pull requests を Read and write）。秘密鍵は App の設定の Credentials → Key pairs で作る
2. repo の admin で `gh` にログインした状態で、次を流す（environment・secret・variable・ruleset を作る。何度流してもよい）

```sh
APP_ID=<App ID> APP_CLIENT_ID=<Client ID> APP_PEM=<.pem のパス> bash setup/setup.sh
```

`store` の承認者はスクリプトを流した人になる（`STORE_REVIEWER` で変えられる）。
