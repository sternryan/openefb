# OpenEFB External STT A/B Evaluation CLI

Offline evaluation harness for comparing an OpenAI-compatible `/v1/audio/transcriptions` endpoint against an exported `.openefb` Capture Bundle v1.

## Features
- Verifies `.wav.done.json` SHA-256 chunk receipts before sending any audio.
- Calls `POST <base-url>/v1/audio/transcriptions` with `response_format=verbose_json` and retry backoff on transient errors.
- Reads API tokens only from an environment variable (`--api-key-env`) without logging secrets.
- Computes normalized Word Error Rate (`--reference`), aviation phraseology token recall (altitudes, headings, runways, squawks, frequencies), and per-chunk latency into JSONL (`--out`).

## Usage

Dry-run integrity & metrics check (no network call):
```bash
python3 tools/ab-eval/ab_eval.py \
  --bundle /path/to/flight.openefb \
  --model my-stt-model \
  --reference /path/to/reference.txt \
  --out results.jsonl \
  --dry-run
```

Live evaluation against an OpenAI-compatible endpoint:
```bash
python3 tools/ab-eval/ab_eval.py \
  --bundle /path/to/flight.openefb \
  --base-url http://127.0.0.1:8080 \
  --model my-stt-model \
  --api-key-env STT_API_TOKEN \
  --reference /path/to/reference.txt \
  --out results.jsonl
```

Run tests:
```bash
python3 -m unittest discover -s tools/ab-eval/tests -v
```
