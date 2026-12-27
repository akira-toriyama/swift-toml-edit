# CLAUDE.md — swift-toml-edit

## これは何か
- `swift-toml-edit` は、atelier family で**唯一の**、書式を保つ TOML ライブラリ（Swift に欠けていた toml_edit /
  tomlkit）。module 名は `Toml`（`Algorithms` / `OrderedCollections` と同じ、修飾の無い idiomatic な名前）。これは
  atelier の refactor の **Sill-1** にあたる。sill の、書式を失う `Toml` module をすべて置き換えたもので、5 つの利用者
  （perch / wand / chord / facet / ConfigSchema）がこれを import する。
- 独立した OSS の repo で、atelier の中には無い。family の「新しい repo を作らない」規則の、**明示された**例外にあたる
  （正しさが決定的に重要、sill に CI が無かった、自己完結している、Swift の OSS の実際の空白を埋める、きれいな最終形に
  なる）。設計の brief の正本は atelier の `docs/swift-toml-edit.md`。進捗の記録は atelier の `docs/refactor.md`
  §Roadmap（Sill-1）。その内容をここで書き直さず、リンクする。

## 使命: 書式を保つ
- この family の TOML の設定は手で整えられている。コメント、順序、空行、インデント、`#:schema` pragma には意味がある。
  ライブラリはそれらを round-trip **しなければならない**。最初の実需は、array-of-tables のブロック（`[[tome.item]]` /
  `[[cast.rule]]`）の編集、つまり並べ替えと削除を、周りの書式を乱さずに行うこと（wand#130 / facet の DnD）。

## アーキテクチャ: 1 つの lossless DOM と lossy projection
- **lossless な `Toml.Annotated` DOM**: 値型（struct/enum）で Sendable。各 node は、元の綴りと、付随する trivia を
  持つ。編集は**関数的**で、`reorderingArrayOfTables(...)` / `removing(...)` は**新しい**文書を返す（Swift の値の
  意味論）。その場で書き換える API は無い。DOM の node の型は `Annotated` の下に入れ子にしてある
  （`Toml.Annotated.Block` / `.Body` / `.Entry`）。lossy 側の名前 `Toml.Value` と衝突させないため。
- **lossy projection**: 値だけが欲しい利用者のための、読み取りの API。`parse`（入れ子、strict）、`parseWithSpans`、
  `Value`、各 accessor がそれにあたる。`parse` と `Value` は、sill の `Toml` が持っていたのと**同じ**名前にしてある。
  engine は 1 つ。`parseWithSpans`（2.3.0、t-0030/chord#159）が、入れ子の tree を lossless DOM から導き、
  entry ごと・header ごとの行と列の span（`SpannedTree`/`PathSegment`/`EntrySpans`）を足す。これは chord の、列まで
  正確な `(config.toml:N:C)` の警告のためにある。`parse` は、その `.tree` を返す（v3.0.0 から）。
  値の読み手も 1 つ（`ValueReader.swift`）。`parse` と `Annotated.Entry.value` が同じ読み手を通るので、tree と DOM は
  値の意味で食い違わない。読み手は、値の綴りをそのまま読む。string の境目は、tiler と同じ `lexScanQuoted` が決める。
  値を行に分けてつなぎ直さず、読めない部分を飛ばさない。全体を読めない値では、`parse` は throw し、`Entry.value` は
  nil を返す。
  `parse` の契約は、ParseWithSpansTests と LossyProjectionTests が固定している。CRLF の文書は正しく parse される。
  throw するのは、三重引用符の綴り、tiler が拒むゴミ（コメントの中の制御文字、`[]` の header、不正な bare key）、
  inline table の不正な key（`invalidInlineTableKeyIsNotRead` が固定している）、改行で壊れた値（string が改行を
  またぐ、inline table が自分の改行を持つ、値が閉じた後に行が残る。`valueBrokenAtALineBreakIsNotRead` が固定して
  いる）。
  flat で lenient な `parseFlat` と、その結果の型 `Document` は、v4.0.0 で削除した（t-hdft）。呼ぶ code が family に
  無くなり、`parse` が値を `parseFlat` に通していたために、行をつなぐ動きと読めない行を落とす動きが strict な
  `parse` に漏れていた。行 scanner は残っていない。足し直さない。
  出どころの記録: `parse` の `Value.arrayOfTables` が持つのは `[Row]`（各行の `fields` と、`[[header]]` の
  `SourceSpan`。`Span.swift` を見る）で、素の `[[String: Value]]` **ではない**。これは、以前の合成した
  `__line__`/`lineKey` という dict の key を置き換えた（2.0.0）。型の付いた位置なので、ユーザーの key を隠すことが無く、
  利用者が行を複製するときは値のコピーに載って運ばれる。
- 編集の操作は、意図して**最小**にしてある。1 つ目は、AoT の並べ替え・削除と serialize。2 つ目は、v2.1.0 から
  （t-12az、facet の設定の自動保存の前提）の、要素ごとの**値**の書き込み（AoT の 1 要素への `settingValue` /
  `upsertingValue`、std table の下の `settingArrayValue`。値は公開の `Toml.encode` で綴る）。3 つ目は、v2.3.0
  （t-sgqk、facet の isolate-desktop の `match` の保存）の、scalar 版の対 `settingValue(_:atTable:forKey:)`。単一の
  `[path]` の table の 1 entry に使う（engine と no-op の guard は、array の形と同じ）。ゼロからの emit と、新しい AoT の
  要素を丸ごと**追加**することは YAGNI のままで、足さない。

## 不変条件（破るくらいなら死ぬ）
- **round-trip の byte 一致**: ブロックを変えなければ、read→write は byte 単位で一致する。1 つのブロックを変えても、
  ほかのブロックはすべて（CRLF / BOM / 混在したインデントも）そのまま残る。
- **書式の完全な保持**: parse できるものは、すべて round-trip できる。lossless の parse も lossy projection も
  strict で、読めない行を飛ばす読み方は、どの層にも無い。
- **trivia の帰属**: コメントと空行は、その**直後に続く** header のブロックと一緒に動く。ファイル先頭の、ファイル全体への
  コメントは、文書レベルの trivia になる（wand#129 の規則）。
- **daemon は設定を書かない**（family の規則）: このライブラリは String/DOM → String だけで、ファイル IO は**しない**。
  編集した出力は呼び出し側に渡る。
- **依存ゼロ**（純粋な Swift + Foundation、SwiftPM の TOML への依存なし）、**Sendable**、**clockless**（壁時計を
  読まない）。family の原則にあたる。

## CI
- 正しさが製品なので、CI が gate になる。macOS **と** Linux の両方での build+test（`ci.yml`）、package 内の実行ファイル
  `toml-decode` / `toml-encode` に対する公式の `toml-test` の適合 suite（v1.0 の網羅の基準）、family の実際の設定に
  対する round-trip の byte 一致の golden（`Tests/TomlTests/Fixtures` にコミット済み）がある。macOS の job は、family で
  共有する composite action `swift-build` を動かす。アプリの repo が build に使うものと同じ。v1.0 の tag は、適合と
  byte 一致が完全に通ったときだけ切る。
- commit の前に、`swift build` と `swift test` の両方を手元で通す。macOS の toolchain（手元と CI）は、hub の
  [docs/swift-toolchain.md](https://github.com/akira-toriyama/.github/blob/main/docs/swift-toolchain.md) にある。
- Linux は意図して対応している（Foundation だけで、AppKit なし）。Linux と適合の job が有効であり続けるように、コードは
  `canImport(AppKit)` の無い状態に保つ。

## family から受け継いだ慣習
- commit: 文法の正本は、この repo の [glyph.toml](glyph.toml) で、reusable の commit-lint が強制する。文章の規則は、
  fleet の [CONTRIBUTING.md](https://github.com/akira-toriyama/.github/blob/main/CONTRIBUTING.md)。shortcode は
  `glyph emoji` の一覧から選ぶ。glyph が release の版と notes を commit から導く（main への push ごとの rolling draft。
  draft を publish すると tag が切られる）。ライセンスは MIT。
- maintainer には日本語で返答する（コードと識別子は、既存の英語の慣習のままにする）。
- brief の実装順は、すべて**完了**した。ライブラリは family の実際の設定を golden にして作られ、5 つの利用者はすべて
  外部の `Toml` package を import している（切り替えは、計画した 1 回の波ではなく少しずつ入った。最終形は同じ）。sill の
  repo の中にあった `Toml` は削除された。今の状態は、ここではなく、各利用者の `Package.resolved` にある。アプリの書き戻しの
  UX（wand#130 など）は別の製品の作業で、まだこれから。
