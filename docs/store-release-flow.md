# store 申請と dev TestFlight 配布のフロー

GitHub Actions の WIF（Workload Identity Federation）を用途ごとの pool に分け、PR や release ブランチの変更から本番の secret・証明書・ストアへの提出に触れられないようにする設計のうち、store 申請と dev TestFlight 配布の部分。

## store への申請 - `.github/workflows/deploy-app.yml`

### 現状

```mermaid
flowchart LR
  label["create-store ラベル<br/>（PR の定義とコード）"] --> job["deploy-app.yml の deploy-store job"]
  job -- "共有の pool と SA" --> sm[("Secret Manager（本番）")]
  job -- "app-google-play + android-release" --> gp[("Google Play")]
  job -- "既存の pool と SA" --> gcs[("debug symbols バケットの store/")]
```

store への申請は、本番の secret と Google Play への書き込みを使う、最も権限の強い処理である。それにもかかわらず、PR のラベルで起動している。「release / hotfix branch のときだけ」という条件も PR 側の YAML で判定しているので、branch を push できる人なら書き換えて回避できる。

読んでいる secret は、`mobile-app-secret-prd`、`native-{ios,android}-app-secret-prd`、`ios-cert-prd` である。

### 変更

```mermaid
flowchart LR
  dispatch["main からの workflow_dispatch<br/>入力: release / hotfix PR の番号"] --> create_tag

  subgraph tagging["trusted: create-tag.yml（main の定義）"]
    create_tag["head に 3 Approve があるかを確かめ<br/>GitHub App で head の commit にタグを作る"]
  end

  create_tag --> tag["リリースタグの push<br/>X.Y.Z-N"]

  subgraph deploy["trusted: deploy-store.yml（Approve 済みの head に付けたタグの定義とコード）"]
    entry["setup<br/>バージョン・コード生成"] --> run["build-ios / build-android<br/>environment build/store_app<br/>提出の鍵なし"]
    run -- "artifact（ipa / aab、debug symbols）" --> submit["publish-ios / publish-android<br/>environment store で承認、提出・通知"]
  end

  tag --> entry
  run -- "gh-app-deploy-store" --> sm[("Secret Manager（本番）<br/>読み取りのみ")]
  submit -- "App Store Connect API キー" --> asc[("App Store Connect")]
  submit -- "Google Play の pool" --> gp[("Google Play")]
  submit -- "gh-app-publish-store" --> gcs[("debug symbols バケットの store/")]
```

OTA と違い、store はビルドの時点で本番の証明書と secret が要る。そのため、ビルドを untrusted に置くことはできず、ビルドごと trusted なトリガーに移す。ガイドの「tag で起動する workflow」の形にし、今の「申請してからタグを作る」順序を「タグを作ってから、そのタグで申請する」に入れ替える。`create-store` ラベルは廃止する。

タグは、release / hotfix PR の上ではなく、trusted な場所から打つ。PR のラベルで起動する今の `create-tag.yml` は、PR の head の定義で動くので、そこに置いた GitHub App の鍵を PR の変更で使えてしまう。そこで、`create-tag.yml` を main からの `workflow_dispatch` に変え、入力に PR の番号を受け取る。タグを打つ前に、PR が open で同じ repo の `release-*` / `hotfix-*` から出ていること、`reviewDecision` が `APPROVED` であること、head の commit に 3 人の Approve があることを確かめる。main と conflict するかは見ない。タグを付けてビルドするのは head の commit そのもので、main と merge した結果ではないためである。古いタグから切る hotfix は main と conflict しやすく、ここで止めると conflict を直すたびに head が進んで Approve し直しになる。conflict は、提出の後で main に戻すときに直す。Approve は、各レビュアーの最新のレビューが head の commit に対する Approve であるものだけを数え、古い commit への Approve は無効（stale）として扱う。`reviewDecision` は、main の ruleset で stale な Approve を取り消していないと、Approve の後に commit を足しても `APPROVED` のままになる（この repo で確認）ので、これだけでは判定に使えない。タグは、確かめた head の commit に、checkout せず API で作る。tagger の GitHub App の鍵は、Deployment branches を main に限った environment `tag` に置き、ほかの branch の workflow から使えないようにする。`create-tag` ラベルは廃止する。

ruleset の承認数（Required approvals）は、PR の base の branch に対してかかる。release / hotfix PR の base は main なので、release / hotfix ブランチの ruleset では「この PR に 3 Approve」を強制できず、main の ruleset で 3 にすると通常の PR にも 3 Approve が要る。そのため、3 Approve と stale の判定は `create-tag.yml` で行う。

そのうえで、ビルドとストアへの提出を分ける。ビルドの job では、タグの定義とコード（アプリ、Gradle、Xcode、Dart のビルド処理、composite action、スクリプト）が動く。この job に提出の権限があると、ビルド処理の中から提出の鍵に触れられる。そこで、ビルドの job には Secret Manager の読み取りと署名の情報だけを渡し、成果物を artifact に上げるところまでにする。App Store Connect と Google Play への提出、debug symbols の upload、Slack への通知は、同じ run の別の job（`publish-ios` / `publish-android`）に分ける。

ビルドも提出も trusted なので、OTA のように `workflow_run` で別の workflow に分ける必要はない。それでも job を分けるのは、ビルドの job では依存のビルド処理（Gradle のプラグイン、CocoaPods のスクリプト、pub のビルドフックなど）というレビューしていないコードも動くためである。依存が乗っ取られても提出の鍵に触れられないよう、提出の鍵は別の runner で動く提出の job だけに渡す。1 つの run にまとめることで、artifact 名やタグ名から情報を取り出す処理や、メタデータの取り込みが要らなくなり、失敗した job だけを同じ run で再実行できる。

提出の job は、タグを checkout し、artifact の中身をファイルとして扱うだけで実行しない。fastlane とメタデータ（`fastlane/<OS>/metadata`、スクリーンショット、`RELEASENOTES.md`）はタグのものを使う。バージョンとビルド番号は `setup` job がタグの `pubspec.yaml` から決め、タグ名と一致することを確かめてから、ビルドと提出の両方に渡す。

ビルドと提出の job は、reusable workflow に分けず `deploy-store.yml` に直接書き、タグの定義で動かす。reusable workflow を repo 名付きの `@main` で呼んでも、固定できるのは YAML に書いた手順だけで、checkout した後のスクリプト、composite action、ビルド処理はタグ側のものが動く。守りたいもの（ビルドに渡る secret、署名されるバイナリ）は結局タグの中身で決まるので、`@main` は関門にならない。関門は「Approve 済みの head にしかタグを作れない」こと（`create-tag.yml` の確認とタグの ruleset）であり、定義もコードと同じくこの関門で守る。`@main` にすると、release ブランチで workflow を直しても main に merge するまで効かない、という欠点だけが残る。

pool は、`job_workflow_ref` を `<repo>/.github/workflows/deploy-store.yml@<ref>` とし、`ref` がリリースタグのパターン（`refs/tags/X.Y.Z-N`）に一致すること、`event_name` が `push` であること、environment で絞る。タグ名は毎回変わるので、`ref` は固定せずパターンで見る。

ビルドできるタグは GitHub 側でも絞る。ビルド用の environment `build/store_app` を新設し、Deployment tags をリリースタグのパターン（`*.*.*-*`）に限る。提出用の environment `store` も、Deployment tags をリリースタグのパターンに限り、承認（Required reviewers、Prevent self-review）を付ける。承認は、ビルドが終わった後、提出の job の直前にかかる。提出の鍵（App Store Connect の API キーなど）は `store` の Environment secrets に置く。あわせて、タグの作成と削除を tagger の GitHub App と管理者に限る ruleset を新設する。今の app には、タグを対象とする ruleset がない。

この形が安全と言えるのは、タグを付けられる commit がレビュー済みのコードだけの場合である。タグを作れるのを `create-tag.yml` と管理者に限り、`create-tag.yml` が head の 3 Approve を確かめるので、レビューなしで release ブランチに push した commit にはタグが付かない。ビルドに渡る secret、提出の鍵、提出されるバイナリの中身は、この確認と `store` の承認で守る。release / hotfix ブランチの ruleset（直接の push・force push・削除の禁止）は、dev TestFlight のビルド対象を守るために別に要る（共通の作業）。

残るリスクは、タグの ruleset を bypass できる管理者が、`create-tag.yml` を通さずにタグを push した場合である。このタグでは、レビューしていない定義とコードが `build/store_app` に入り、`gh-app-deploy-store` で本番の secret と証明書を読める（environment のタグのパターンには一致するため）。提出は `store` の承認（Prevent self-review）で止まるが、ビルドの job は承認の前に動く。bypass を tagger の GitHub App だけにし、管理者が必要なときは一時的に bypass を付ける運用にすると、このリスクを小さくできる（要決定）。

ストア配布用の証明書と Android の署名鍵は、ビルドの job に残る。署名を提出側に移す（iOS は xcarchive から提出側で export、Android は aab を提出側で署名する）と外せるが、作業が大きいので今回は行わない。

Google Play への書き込みは、`gh-app-publish-store` に権限を付ける。

順序の入れ替えには、次の影響がある。

- **リリース告知が早まる**: `announce-release.yml`（Slack へのリリース告知）と `publish-release.yml`（GitHub Release の公開）もタグの push で起動するので、ストアでの公開より前に動く。きっかけを別に移すかを決める（要決定 #1）
- **タグは作り直さない**: `create-tag.yml` は、同じバージョンのタグがあると削除して作り直していたが、エラーにする。提出のやり直しは `deploy-store.yml` の提出の job の re-run で、ビルドからのやり直しはビルド番号を上げて新しいタグで行う
- **release ブランチの workflow の修正も効く**: 定義もタグのものが使われるので、release / hotfix ブランチで直した `deploy-store.yml` は、Approve されてタグが付けば、main への merge を待たずにその申請から効く
- **Datadog の monitor の更新は提出の後に動く**: `update-monitoring-alerts` は提出の job の後に動かす

| pool | workflow | event | ref | environment | 付ける権限 |
| --- | --- | --- | --- | --- | --- |
| `gh-app-deploy-store` | `deploy-store.yml` | `push` | リリースタグのパターン（`job_workflow_ref` は `deploy-store.yml@<ref>`） | `build/store_app` | prd の埋め込む secret とストア配布用の証明書の読み取り |
| `gh-app-publish-store` | `deploy-store.yml` | `push` | リリースタグのパターン（`job_workflow_ref` は `deploy-store.yml@<ref>`） | `store` | prd の debug symbols バケットへの書き込み（Google Play は取り込み後に付ける） |

## dev TestFlight への配布 - `.github/workflows/deploy-app.yml`

### 現状

```mermaid
flowchart LR
  label["create-dev-testflight ラベル<br/>（任意の PR の定義とコード）"] --> job["deploy-app.yml の deploy-dev-testflight job"]
  job -- "共有の pool と SA" --> sm[("Secret Manager<br/>dev の secret と ios-cert-prd")]
  job -- "App Store Connect の API キー" --> tf[("TestFlight")]
```

任意の PR から起動できるが、本番の配布証明書 `ios-cert-prd` を読んでいる。TestFlight へのアップロードにはストア配布用の署名が要り、その p12 が `ios-cert-prd` に入っているため、この証明書は外せない。

### 変更

```mermaid
flowchart LR
  dispatch["main からの workflow_dispatch<br/>入力: ビルドする branch（main、release-*、hotfix-*）"] --> version

  subgraph deploy["trusted: deploy-dev-testflight.yml（main の定義、保護した branch のコード）"]
    version["version<br/>main のコードで App Store Connect から次のバージョンを決める"] --> run["build<br/>_build-dev-testflight.yml<br/>指定した branch のコードをビルド、提出の鍵なし"]
    run -- "artifact（ipa、debug symbols）" --> upload["publish<br/>TestFlight への提出・debug symbols"]
  end

  version -- "App Store Connect の API キー（読み取り）" --> asc[("App Store Connect")]
  run -- "gh-app-deploy-dev-testflight" --> sm[("Secret Manager<br/>dev の secret と ios-cert-store")]
  upload -- "App Store Connect の API キー" --> tf[("TestFlight")]
```

`ios-cert-prd`（ストア配布用の証明書）は、「untrusted から読んでよい secret」の方針で trusted な場所からだけ読むと決めた。そのため、PR のラベルでの起動をやめ、store の申請と同じく、保護した ref のコードだけをビルドし、ビルドと提出を別の job に分ける形にする。`create-dev-testflight` ラベルは廃止する。

起動は main からの `workflow_dispatch` で、入力にビルドする branch を受け取る。受け付けるのは、ruleset で保護する `main`、`release-*`、`hotfix-*` だけで、名前を検証してから `refs/heads/<branch>` として checkout する（同じ名前のタグや commit は指定できない）。認証する job は `<owner>/<repo>/.github/workflows/_build-dev-testflight.yml@main` で呼び、受け取った branch は checkout する ref としてだけ使い、コマンドには展開しない。pool `gh-app-deploy-dev-testflight` の `allowed_runs` は、`workflow_dispatch`、`refs/heads/main`、`job_workflow_ref` を `@refs/heads/main` に固定した組に限る。

store と同じく、ビルドと TestFlight への提出を分ける。ビルドの job では、指定した branch のコード（ビルド処理、composite action、スクリプト）が動くので、App Store Connect の API キーを渡さない。バージョンの決定（App Store Connect の最新バージョンを読む）は、ビルドの前に main のコードだけを動かす `version` job で行い、ビルドに入力として渡す。TestFlight への提出と debug symbols の upload は、同じ run の `publish` job（main のコード）で行い、バージョンとビルド番号は `version` job の出力を使う。

environment は、untrusted なビルドと共用している `dev_app` から移す。ビルドは `build/testflight_app`（Deployment branches は main）、App Store Connect の API キーを使う `version` と提出は `testflight`（同じく main）にする。

ビルドできる branch を保護したものに限るので、store と同じく、ストア配布用の証明書で署名されるのはレビュー済みのコードだけになる。store と同じく、release / hotfix ブランチの ruleset の新設が前提である。PR の branch を dev の TestFlight で確認する用途はなくなり、PR の確認は OTA で行う。

| pool | workflow | event | ref | environment | 付ける権限 |
| --- | --- | --- | --- | --- | --- |
| `gh-app-deploy-dev-testflight` | `deploy-dev-testflight.yml` | `workflow_dispatch` | `refs/heads/main`（`job_workflow_ref` も `_build-dev-testflight.yml@refs/heads/main` に固定） | `build/testflight_app` | dev の埋め込む secret とストア配布用の証明書の読み取り |

提出の job は GCP を使わない（TestFlight への提出と Datadog への upload だけ）ので、pool を作らない。
