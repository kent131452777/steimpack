"""Offline tests for the public reference fixture download policy."""
from datetime import datetime, timezone
from io import BytesIO
from unittest import TestCase, main
from unittest.mock import patch
from urllib.error import HTTPError

import reference_data as refs


URL = "https://example.org/fixture"


def http_error(code, headers):
    return HTTPError(URL, code, "test response", headers, None)


class FetchTest(TestCase):
    def test_rate_limit_waits_for_server_then_returns_original_bytes(self):
        now = datetime(2026, 1, 1, tzinfo=timezone.utc).timestamp()
        for header, wait in [("17", 17), ("Thu, 01 Jan 2026 00:00:13 GMT", 13)]:
            with self.subTest(header=header), patch.object(refs, "time", return_value=now), \
                    patch.object(refs, "sleep") as delay, patch.object(refs, "urlopen", side_effect=[
                        http_error(429, {"Retry-After": header}), BytesIO(b"golden")]):
                self.assertEqual(refs.fetch(URL), b"golden")
                delay.assert_called_once_with(wait)

    def test_permanent_failure_and_long_cooldown_do_not_retry(self):
        for code, headers in [(404, {}), (429, {"Retry-After": "600"})]:
            with self.subTest(code=code), patch.object(refs, "sleep") as delay, \
                    patch.object(refs, "urlopen", side_effect=http_error(code, headers)) as call:
                with self.assertRaisesRegex(RuntimeError, "example.org/fixture"):
                    refs.fetch(URL)
                call.assert_called_once()
                delay.assert_not_called()


if __name__ == "__main__":
    main()
