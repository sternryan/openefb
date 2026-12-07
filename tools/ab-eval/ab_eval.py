#!/usr/bin/env python3
"""Offline A/B evaluation CLI harness for OpenEFB flight bundles.

Reads an exported Capture Bundle v1 directory, verifies chunk SHA-256 receipts,
transcribes each WAV chunk against any OpenAI-compatible `/v1/audio/transcriptions`
endpoint (or runs in `--dry-run` mode), computes Word Error Rate (WER) and
aviation phraseology token recall against an optional reference transcript, and
appends JSONL evaluation metrics.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import sys
import time
import urllib.error
import urllib.request
import uuid
import wave
from collections import Counter
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple


try:
    import httpx as _httpx  # Optional faster HTTP client
except ImportError:  # pragma: no cover - stdlib fallback always available
    _httpx = None


_WORD_CLEAN_RE = re.compile(r"[^a-z0-9']+")
_ALTITUDE_RE = re.compile(
    r"\b(?:climb|descend|maintain)(?:ing)?(?:\s+(?:and\s+)?maintain(?:ing)?|\s+to)?\s+"
    r"(?:(?:flight\s+level|fl)\s*\d{3}|\d{1,2},?\d{3}|\d{3})\b",
    re.IGNORECASE,
)
_HEADING_RE = re.compile(r"\b(?:heading|hdg|fly)\s+\d{3}\b", re.IGNORECASE)
_RUNWAY_RE = re.compile(r"\b(?:runway|rwy)\s+\d{1,2}(?:\s*(?:left|right|center|centre|[lcr]))?\b", re.IGNORECASE)
_SQUAWK_RE = re.compile(r"\b(?:squawk|squawking)\s+\d{4}\b", re.IGNORECASE)
_FREQ_RE = re.compile(r"(?<![0-9a-z.])\d{3}\.\d{1,3}(?![0-9a-z.])", re.IGNORECASE)


def normalize_words(text: str) -> List[str]:
    lowered = text.lower().replace("\u2019", "'")
    cleaned = _WORD_CLEAN_RE.sub(" ", lowered)
    return [tok for tok in cleaned.split() if tok]


def compute_wer(reference: str, hypothesis: str) -> float:
    """Compute word-level Levenshtein error rate (0.0 = exact match)."""
    ref_words = normalize_words(reference)
    hyp_words = normalize_words(hypothesis)
    if not ref_words:
        return 0.0 if not hyp_words else 1.0

    prev = list(range(len(hyp_words) + 1))
    for i, rw in enumerate(ref_words, start=1):
        curr = [i]
        for j, hw in enumerate(hyp_words, start=1):
            cost = 0 if rw == hw else 1
            curr.append(min(curr[-1] + 1, prev[j] + 1, prev[j - 1] + cost))
        prev = curr
    return round(prev[-1] / float(len(ref_words)), 4)


def extract_phraseology_tokens(text: str) -> Dict[str, List[str]]:
    def norm(items: List[str]) -> List[str]:
        return [" ".join(m.lower().split()) for m in items]

    return {
        "altitude": norm(_ALTITUDE_RE.findall(text)),
        "heading": norm(_HEADING_RE.findall(text)),
        "runway": norm(_RUNWAY_RE.findall(text)),
        "squawk": norm(_SQUAWK_RE.findall(text)),
        "frequency": norm(_FREQ_RE.findall(text)),
    }


def phraseology_metrics(hypothesis: str, reference: Optional[str] = None) -> Dict[str, Any]:
    hyp_tokens = extract_phraseology_tokens(hypothesis)
    counts = {k: len(v) for k, v in hyp_tokens.items()}
    result: Dict[str, Any] = {
        "counts": counts,
        "total_tokens": sum(counts.values()),
    }
    if reference is not None:
        ref_tokens = extract_phraseology_tokens(reference)
        ref_counts = Counter((k, v) for k, vals in ref_tokens.items() for v in vals)
        hyp_counts = Counter((k, v) for k, vals in hyp_tokens.items() for v in vals)
        total_ref = sum(ref_counts.values())
        matched = sum(min(count, hyp_counts[key]) for key, count in ref_counts.items())
        result["reference_total_tokens"] = total_ref
        result["matched_tokens"] = matched
        result["token_recall"] = round(matched / float(total_ref), 4) if total_ref else 1.0
    return result


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        while True:
            buf = f.read(65536)
            if not buf:
                break
            h.update(buf)
    return h.hexdigest()


def wav_duration_seconds(path: Path) -> float:
    with wave.open(str(path), "rb") as w:
        rate = w.getframerate()
        frames = w.getnframes()
        return round(frames / float(rate), 4) if rate > 0 else 0.0


def discover_and_verify_chunks(bundle_dir: Path) -> Tuple[Dict[str, Any], List[Dict[str, Any]]]:
    if not bundle_dir.is_dir():
        raise FileNotFoundError(f"Bundle directory not found: {bundle_dir}")

    manifest: Dict[str, Any] = {}
    manifest_path = bundle_dir / "manifest.json"
    if manifest_path.is_file():
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))

    wav_candidates = sorted(bundle_dir.glob("*.wav"))
    if not wav_candidates and (bundle_dir / "audio").is_dir():
        wav_candidates = sorted((bundle_dir / "audio").glob("*.wav"))
    if not wav_candidates:
        raise ValueError(f"No WAV chunks found in bundle: {bundle_dir}")

    verified: List[Dict[str, Any]] = []
    for wav_path in wav_candidates:
        receipt_path = wav_path.parent / f"{wav_path.name}.done.json"
        if not receipt_path.is_file():
            raise ValueError(f"Missing chunk receipt: {receipt_path.name}")
        actual_sha = sha256_file(wav_path)
        actual_bytes = wav_path.stat().st_size
        receipt = json.loads(receipt_path.read_text(encoding="utf-8"))
        expected_sha = str(receipt.get("sha256", "")).strip().lower()
        if not expected_sha:
            raise ValueError(f"Empty sha256 in receipt: {receipt_path.name}")
        if expected_sha != actual_sha.lower():
            raise ValueError(
                f"SHA-256 mismatch for {wav_path.name}: expected {expected_sha}, got {actual_sha}"
            )
        duration_s = wav_duration_seconds(wav_path)
        verified.append(
            {
                "name": wav_path.name,
                "path": wav_path,
                "bytes": actual_bytes,
                "sha256": actual_sha,
                "duration_seconds": duration_s,
                "receipt_verified": receipt is not None,
            }
        )
    return manifest, verified


def encode_multipart_form(
    fields: Dict[str, str],
    file_field: str,
    file_name: str,
    file_bytes: bytes,
) -> Tuple[bytes, str]:
    boundary = f"OpenEFB-{uuid.uuid4().hex}"
    parts: List[bytes] = []
    for key, value in fields.items():
        parts.append(
            (
                f"--{boundary}\r\n"
                f'Content-Disposition: form-data; name="{key}"\r\n\r\n'
                f"{value}\r\n"
            ).encode("utf-8")
        )
    parts.append(
        (
            f"--{boundary}\r\n"
            f'Content-Disposition: form-data; name="{file_field}"; filename="{file_name}"\r\n'
            f"Content-Type: audio/wav\r\n\r\n"
        ).encode("utf-8")
    )
    parts.append(file_bytes)
    parts.append(f"\r\n--{boundary}--\r\n".encode("utf-8"))
    return b"".join(parts), f"multipart/form-data; boundary={boundary}"


def _parse_stt_payload(raw_bytes: bytes) -> str:
    text_body = raw_bytes.decode("utf-8", errors="replace").strip()
    if not text_body:
        return ""
    if text_body.startswith("{"):
        payload = json.loads(text_body)
        if isinstance(payload.get("segments"), list) and payload["segments"]:
            joined = " ".join(str(seg.get("text", "")).strip() for seg in payload["segments"] if str(seg.get("text", "")).strip())
            if joined:
                return joined
        return str(payload.get("text", "")).strip()
    return text_body


def transcribe_chunk_http(
    base_url: str,
    model_id: str,
    wav_path: Path,
    api_token: Optional[str],
    timeout_s: float,
    max_retries: int = 2,
    retry_delay_s: float = 0.25,
    expected_sha256: Optional[str] = None,
) -> str:
    url = base_url.rstrip("/")
    endpoint = f"{url}/audio/transcriptions" if url.endswith("/v1") else f"{url}/v1/audio/transcriptions"
    audio_bytes = wav_path.read_bytes()
    if expected_sha256 is not None:
        actual_sha = hashlib.sha256(audio_bytes).hexdigest().lower()
        if actual_sha != expected_sha256.lower():
            raise ValueError(
                f"Chunk modified after verification ({wav_path.name}): expected {expected_sha256}, got {actual_sha}"
            )
    body, content_type = encode_multipart_form(
        fields={"model": model_id, "response_format": "verbose_json"},
        file_field="file",
        file_name=wav_path.name,
        file_bytes=audio_bytes,
    )
    headers = {"Content-Type": content_type, "Accept": "application/json"}
    if api_token:
        headers["Authorization"] = f"Bearer {api_token}"

    last_err: Optional[Exception] = None
    for attempt in range(max_retries + 1):
        try:
            if _httpx is not None:
                with _httpx.Client(timeout=timeout_s) as client:
                    resp = client.post(endpoint, content=body, headers=headers)
                status = resp.status_code
                resp_bytes = resp.content
            else:
                req = urllib.request.Request(endpoint, data=body, headers=headers, method="POST")
                try:
                    with urllib.request.urlopen(req, timeout=timeout_s) as resp:
                        status = resp.status
                        resp_bytes = resp.read()
                except urllib.error.HTTPError as he:
                    status = he.code
                    resp_bytes = he.read()

            if status in (401, 403):
                raise PermissionError(f"External STT authentication failed (HTTP {status})")
            if status == 429 or 500 <= status <= 599:
                last_err = RuntimeError(f"Transient HTTP {status}")
                if attempt < max_retries:
                    time.sleep(retry_delay_s * (2 ** attempt))
                    continue
                raise last_err
            if status < 200 or status >= 300:
                snippet = resp_bytes.decode("utf-8", errors="replace")[:200]
                raise RuntimeError(f"External STT failed (HTTP {status}): {snippet}")
            return _parse_stt_payload(resp_bytes)
        except (urllib.error.URLError, TimeoutError) as exc:
            last_err = exc
            if attempt < max_retries:
                time.sleep(retry_delay_s * (2 ** attempt))
                continue
            raise
    raise RuntimeError(str(last_err or "Unknown transcription failure"))


def evaluate_bundle(
    bundle_dir: Path,
    base_url: str,
    model_id: str,
    api_token: Optional[str],
    reference_text: Optional[str],
    timeout_s: float,
    dry_run: bool,
) -> Dict[str, Any]:
    manifest, chunks = discover_and_verify_chunks(bundle_dir)
    started = time.monotonic()
    chunk_results: List[Dict[str, Any]] = []
    transcript_parts: List[str] = []

    for chunk in chunks:
        c_start = time.monotonic()
        if dry_run:
            hyp = f"[dry-run {chunk['name']}]"
        else:
            hyp = transcribe_chunk_http(
                base_url=base_url,
                model_id=model_id,
                wav_path=chunk["path"],
                api_token=api_token,
                timeout_s=timeout_s,
                expected_sha256=chunk["sha256"],
            )
        c_elapsed = round(time.monotonic() - c_start, 4)
        transcript_parts.append(hyp)
        chunk_results.append(
            {
                "name": chunk["name"],
                "duration_seconds": chunk["duration_seconds"],
                "latency_seconds": c_elapsed,
                "sha256": chunk["sha256"],
                "receipt_verified": chunk["receipt_verified"],
                "text": hyp,
            }
        )

    total_latency = round(time.monotonic() - started, 4)
    total_audio_s = round(sum(c["duration_seconds"] for c in chunks), 4)
    full_hypothesis = " ".join(p for p in transcript_parts if p).strip()

    record: Dict[str, Any] = {
        "bundle": str(bundle_dir),
        "flight_id": manifest.get("flight_id"),
        "session_id": manifest.get("session_id"),
        "dry_run": dry_run,
        "base_url": base_url,
        "model": model_id,
        "chunk_count": len(chunks),
        "total_audio_seconds": total_audio_s,
        "total_latency_seconds": total_latency,
        "realtime_factor": round(total_latency / total_audio_s, 4) if total_audio_s > 0 else None,
        "phraseology": phraseology_metrics(full_hypothesis, reference=reference_text),
        "hypothesis": full_hypothesis,
        "chunks": chunk_results,
    }
    if reference_text is not None:
        record["wer"] = compute_wer(reference_text, full_hypothesis)
    return record


def main(argv: Optional[List[str]] = None) -> int:
    parser = argparse.ArgumentParser(description="OpenEFB External STT A/B Evaluation CLI")
    parser.add_argument("--bundle", required=True, type=Path, help="Path to exported .openefb bundle directory")
    parser.add_argument("--base-url", default="http://127.0.0.1:8080", help="OpenAI-compatible STT base URL")
    parser.add_argument("--model", required=True, help="Model ID passed in POST /v1/audio/transcriptions")
    parser.add_argument("--api-key-env", default="", help="Optional env var name containing Bearer token")
    parser.add_argument("--reference", type=Path, default=None, help="Optional reference transcript file (.txt or JSON)")
    parser.add_argument("--out", type=Path, default=None, help="Append JSONL evaluation record to this path")
    parser.add_argument("--timeout", type=float, default=60.0, help="Per-chunk HTTP timeout in seconds")
    parser.add_argument("--dry-run", action="store_true", help="Verify bundle SHA-256 and emit metrics without HTTP calls")
    args = parser.parse_args(argv)

    api_token = os.environ.get(args.api_key_env, "").strip() if args.api_key_env else None
    reference_text: Optional[str] = None
    if args.reference is not None:
        raw_ref = args.reference.read_text(encoding="utf-8")
        if args.reference.suffix.lower() == ".json":
            parsed = json.loads(raw_ref)
            reference_text = str(parsed.get("text", "")).strip()
        else:
            reference_text = raw_ref.strip()

    record = evaluate_bundle(
        bundle_dir=args.bundle,
        base_url=args.base_url,
        model_id=args.model,
        api_token=api_token or None,
        reference_text=reference_text,
        timeout_s=args.timeout,
        dry_run=args.dry_run,
    )
    line = json.dumps(record, ensure_ascii=False)
    if args.out is not None:
        args.out.parent.mkdir(parents=True, exist_ok=True)
        with args.out.open("a", encoding="utf-8") as f:
            f.write(line + "\n")
    print(line)
    return 0


if __name__ == "__main__":  # pragma: no cover
    sys.exit(main())
