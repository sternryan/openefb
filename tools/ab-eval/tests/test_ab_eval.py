import hashlib
import http.server
import json
import os
import sys
import tempfile
import threading
import unittest
import wave
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
import ab_eval  # noqa: E402


def write_test_wav(path: Path, seconds: float = 0.5, rate: int = 16000) -> None:
    frames = int(seconds * rate)
    with wave.open(str(path), "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(rate)
        w.writeframes(b"\x00\x00" * frames)


def make_bundle(root: Path, tamper_sha: bool = False) -> Path:
    bundle = root / "sample.openefb"
    bundle.mkdir(parents=True, exist_ok=True)
    manifest = {
        "schema_version": 1,
        "flight_id": "11111111-1111-1111-1111-111111111111",
        "session_id": "20261207T120000Z_TEST",
        "source": "iphone",
        "started_at_utc": "2026-12-07T12:00:00Z",
        "sealed": True,
    }
    (bundle / "manifest.json").write_text(json.dumps(manifest), encoding="utf-8")
    wav_path = bundle / "chunk_0000.wav"
    write_test_wav(wav_path)
    digest = hashlib.sha256(wav_path.read_bytes()).hexdigest()
    receipt = {
        "bytes": wav_path.stat().st_size,
        "frames": 8000,
        "sha256": ("0" * 64) if tamper_sha else digest,
        "started_utc": "2026-12-07T12:00:00Z",
        "ended_utc": "2026-12-07T12:00:01Z",
    }
    (bundle / "chunk_0000.wav.done.json").write_text(json.dumps(receipt), encoding="utf-8")
    return bundle


class _MockState:
    def __init__(self, fail_first_503: bool = False, force_401: bool = False, expected_auth: str = "") -> None:
        self.fail_first_503 = fail_first_503
        self.force_401 = force_401
        self.expected_auth = expected_auth
        self.calls = 0


def make_handler(state: _MockState):
    class Handler(http.server.BaseHTTPRequestHandler):
        def do_POST(self) -> None:
            length = int(self.headers.get("Content-Length", "0"))
            _ = self.rfile.read(length)
            state.calls += 1

            if self.path != "/v1/audio/transcriptions":
                self.send_response(404)
                self.end_headers()
                return

            if state.force_401 or (state.expected_auth and self.headers.get("Authorization") != state.expected_auth):
                self.send_response(401)
                self.end_headers()
                return

            if state.fail_first_503 and state.calls == 1:
                self.send_response(503)
                self.end_headers()
                self.wfile.write(b"busy")
                return

            payload = {
                "text": "Climb and maintain 5000 squawk 1234",
                "segments": [
                    {"start": 0.0, "end": 0.5, "text": "Climb and maintain 5000 squawk 1234"}
                ],
            }
            encoded = json.dumps(payload).encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(encoded)))
            self.end_headers()
            self.wfile.write(encoded)

        def log_message(self, format: str, *args) -> None:
            return

    return Handler


class ABEvalTests(unittest.TestCase):
    def test_wer_and_phraseology_metrics(self) -> None:
        self.assertEqual(ab_eval.compute_wer("Climb and maintain 5000", "climb, and maintain 5000!"), 0.0)
        self.assertGreater(ab_eval.compute_wer("Climb and maintain 5000", "Descend and maintain 3000"), 0.4)
        metrics = ab_eval.phraseology_metrics(
            "Climb and maintain 5000, heading 270, squawk 1234, runway 27, 125.5",
            reference="Climb and maintain 5000, heading 270, squawk 1234, runway 27, 125.5",
        )
        self.assertEqual(metrics["token_recall"], 1.0)
        self.assertEqual(metrics["total_tokens"], 5)

    def test_checksum_mismatch_rejected(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            bundle = make_bundle(Path(tmp), tamper_sha=True)
            with self.assertRaises(ValueError):
                ab_eval.discover_and_verify_chunks(bundle)

    def test_dry_run_emits_jsonl(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            bundle = make_bundle(tmp_path)
            ref = tmp_path / "ref.txt"
            ref.write_text("Climb and maintain 5000", encoding="utf-8")
            out_jsonl = tmp_path / "out.jsonl"
            rc = ab_eval.main(
                [
                    "--bundle", str(bundle),
                    "--model", "test-model",
                    "--reference", str(ref),
                    "--out", str(out_jsonl),
                    "--dry-run",
                ]
            )
            self.assertEqual(rc, 0)
            lines = out_jsonl.read_text(encoding="utf-8").strip().splitlines()
            self.assertEqual(len(lines), 1)
            row = json.loads(lines[0])
            self.assertTrue(row["dry_run"])
            self.assertEqual(row["chunk_count"], 1)
            self.assertEqual(row["chunks"][0]["receipt_verified"], True)

    def test_live_mock_server_auth_and_retry(self) -> None:
        state = _MockState(fail_first_503=True, expected_auth="Bearer mock-val-123")
        server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), make_handler(state))
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            with tempfile.TemporaryDirectory() as tmp:
                tmp_path = Path(tmp)
                bundle = make_bundle(tmp_path)
                ref = tmp_path / "ref.txt"
                ref.write_text("Climb and maintain 5000 squawk 1234", encoding="utf-8")
                out_jsonl = tmp_path / "eval.jsonl"
                os.environ["OPENEFB_TEST_STT_TOKEN"] = "mock-val-123"
                try:
                    rc = ab_eval.main(
                        [
                            "--bundle", str(bundle),
                            "--base-url", f"http://127.0.0.1:{server.server_port}",
                            "--model", "test-model",
                            "--api-key-env", "OPENEFB_TEST_STT_TOKEN",
                            "--reference", str(ref),
                            "--out", str(out_jsonl),
                        ]
                    )
                finally:
                    os.environ.pop("OPENEFB_TEST_STT_TOKEN", None)
                self.assertEqual(rc, 0)
                self.assertEqual(state.calls, 2)
                row = json.loads(out_jsonl.read_text(encoding="utf-8").strip())
                self.assertEqual(row["wer"], 0.0)
                self.assertEqual(row["phraseology"]["token_recall"], 1.0)
        finally:
            server.shutdown()
            server.server_close()

    def test_unauthorized_does_not_retry(self) -> None:
        state = _MockState(force_401=True)
        server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), make_handler(state))
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            with tempfile.TemporaryDirectory() as tmp:
                bundle = make_bundle(Path(tmp))
                with self.assertRaises(PermissionError):
                    ab_eval.evaluate_bundle(
                        bundle_dir=bundle,
                        base_url=f"http://127.0.0.1:{server.server_port}",
                        model_id="test-model",
                        api_token="bad-token",
                        reference_text=None,
                        timeout_s=5.0,
                        dry_run=False,
                    )
                self.assertEqual(state.calls, 1)
        finally:
            server.shutdown()
            server.server_close()


    def test_missing_receipt_aborts_before_any_upload(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            bundle = make_bundle(Path(tmp))
            # Add a second WAV without a .done.json receipt
            chunk1 = bundle / "chunk_0001.wav"
            write_test_wav(chunk1)
            state = _MockState()
            server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), make_handler(state))
            thread = threading.Thread(target=server.serve_forever, daemon=True)
            thread.start()
            try:
                with self.assertRaises(ValueError):
                    ab_eval.evaluate_bundle(
                        bundle_dir=bundle,
                        base_url=f"http://127.0.0.1:{server.server_port}",
                        model_id="test-model",
                        api_token=None,
                        reference_text=None,
                        timeout_s=5.0,
                        dry_run=False,
                    )
                self.assertEqual(state.calls, 0)
            finally:
                server.shutdown()
                server.server_close()

    def test_post_verification_tamper_rejected_before_upload(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            bundle = make_bundle(Path(tmp))
            state = _MockState()
            server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), make_handler(state))
            thread = threading.Thread(target=server.serve_forever, daemon=True)
            thread.start()
            try:
                with self.assertRaises(ValueError):
                    ab_eval.transcribe_chunk_http(
                        base_url=f"http://127.0.0.1:{server.server_port}",
                        model_id="test-model",
                        wav_path=bundle / "chunk_0000.wav",
                        api_token=None,
                        timeout_s=5.0,
                        expected_sha256="0" * 64,
                    )
                self.assertEqual(state.calls, 0)
            finally:
                server.shutdown()
                server.server_close()

    def test_repeated_reference_tokens_multiset_recall(self) -> None:
        metrics = ab_eval.phraseology_metrics(
            "Roger heading 270",
            reference="Turn heading 270, later fly heading 270",
        )
        self.assertEqual(metrics["reference_total_tokens"], 2)
        self.assertEqual(metrics["matched_tokens"], 1)
        self.assertEqual(metrics["token_recall"], 0.5)


if __name__ == "__main__":
    unittest.main()
