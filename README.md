# リアルタイム・ボーカル分離とピッチ変更

44.1 kHz の音声を取り込み、Hybrid Demucs で楽曲のボーカルを抽出します。Rubber Band 4 で声のフォルマントと再生速度を維持しながら、ピッチを ±12 半音の範囲で連続的に調整できます。分離結果の出力はステレオです。

## セットアップ

macOS で Python 3.12、uv、Rubber Band 4 を使います。

```sh
brew install rubberband
uv venv --python 3.12
uv pip install -r requirements.txt
.venv/bin/python realtime.py --list-devices
```

初回の分離実行時に約 319 MiB のモデルをダウンロードし、プロジェクト内の `.cache/torch/` に保存します。既存の Torch キャッシュを使うには `TORCH_HOME` を設定します。

## 使い方

Finder で `リアルタイムボーカル処理.app` を開き、入力・出力デバイスと処理モードを選んで「開始」を押します。ピッチはスライダー、またはセント欄に数値を入力して Enter で変更できます。「停止」で音声処理を終了します。初回の開始時に macOS がオーディオ入力（マイク）の使用許可を求めることがあります。

アプリには Python、音声処理ライブラリ、学習済みモデルを同梱しています。この Mac 用の Apple Silicon ビルドです。SwiftUI のソースと再ビルド用のスクリプトは `macos/` にあります。再ビルドする場合は、下のベンチマークを一度実行してモデルを取得し、`macos/build-app.sh` を実行します。

ターミナルから使う場合は、`リアルタイムボーカル処理.command` または以下のコマンドでも起動できます。

### 楽曲からボーカルを抽出してピッチを上げる

プレーヤーの音を BlackHole などの仮想音声デバイスへ流し、そのデバイスを入力に指定します。出力には別のデバイスを選びます。下の番号はこの Mac での例です。接続状況に応じて `--list-devices` の番号またはデバイス名を指定してください。

```sh
.venv/bin/python realtime.py --input 0 --output 2 --cents 300
```

起動後はターミナルで `-150.5` のようにセント値を入力して Enter を押すと、動作中に設定を更新できます。100 セントが 1 半音で、0 にすると元の高さになります。終了は `q` または Ctrl+C です。

### マイクのピッチだけを変える

```sh
.venv/bin/python realtime.py --pitch-only --input 1 --output 2 --cents -200
```

入力が無音の場合は、macOS の「システム設定 → プライバシーとセキュリティ → マイク」で、実行元のターミナルアプリへのアクセスを確認してください。仮想入力でもこの許可が必要な場合があります。マイク入力をモニターするときは、ハウリングを防ぐためにヘッドホンを使用します。単独の歌声や話し声には `--pitch-only` が適しています。

## 遅延と計測

デフォルトの分離モードでは、約 3 秒の分析窓を約 1 秒ずつ進め、ボーカルをクロスフェードでつなぎます。最初の出力には約 2 秒の入力に加え、推論、再生バッファ、音声デバイスの遅延がかかります。この Mac の CPU では、約 1 秒分の分離とピッチ処理に約 0.35 秒かかりました。楽曲のミックスによってボーカルと楽器の分離具合は変わります。

`--hop-seconds 0.5` で待ち時間を短くできます。分析窓も短くなるため、楽曲によって分離品質が変わります。Apple Silicon では `--device mps` で GPU を使って推論できます。`--pitch-only` では分離の待ち時間がなく、ピッチエンジン自体の初期遅延は約 50 ms です。

```sh
.venv/bin/python realtime.py --benchmark --cents 300
.venv/bin/python realtime.py --benchmark --pitch-only --cents 300
```

ベンチマークは合成信号を使い、音声デバイスを開きません。定常処理の最大時間が処理間隔以上の場合は終了コード 1 を返します。利用可能なオプションは `--help` で確認できます。

[Hybrid Demucs の公式チュートリアル](https://docs.pytorch.org/audio/2.8/tutorials/hybrid_demucs_tutorial.html) · [Rubber Band LiveShifter の API](https://breakfastquay.com/rubberband/code-doc/classRubberBand_1_1RubberBandLiveShifter.html)
