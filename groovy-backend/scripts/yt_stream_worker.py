import json
import os
import sys
import yt_dlp

# Ensure deno is in PATH for yt-dlp-ejs challenge solving
deno_bin = os.path.expanduser("~/.deno/bin")
if os.path.isdir(deno_bin):
    os.environ["PATH"] = deno_bin + os.pathsep + os.environ.get("PATH", "")


def find_cookies():
    here = os.path.dirname(os.path.abspath(__file__))
    candidates = [
        os.path.join(here, "..", "cookies.txt"),
        os.path.join(here, "..", "routes", "cookies.txt"),
        "/home/ubuntu/Groovy/groovy-backend/cookies.txt",
        "/home/ubuntu/Groovy/groovy-backend/routes/cookies.txt",
    ]
    for p in candidates:
        p = os.path.abspath(p)
        if os.path.isfile(p):
            return p
    return None


def build_ydl():
    cli_args = [
        "-f", "140/251/ba/bestaudio/best",
        "--no-playlist",
        "--no-warnings",
        "--no-check-certificates",
        "--skip-download",
        "--quiet",
        "--js-runtimes", "deno",
    ]
    cookies = find_cookies()
    if cookies:
        cli_args.extend(["--cookies", cookies])
    _, _, _, ydl_opts = yt_dlp.parse_options(cli_args)
    return yt_dlp.YoutubeDL(ydl_opts)


def main():
    ydl = build_ydl()
    for raw_line in sys.stdin:
        line = raw_line.strip()
        if not line:
            continue
        req_id = None
        try:
            req = json.loads(line)
            req_id = req.get("id")
            video_id = req.get("videoId", "").strip()
            if not video_id:
                raise ValueError("Missing videoId")

            info = ydl.extract_info(
                f"https://www.youtube.com/watch?v={video_id}",
                download=False,
            )
            stream_url = info.get("url") if info else None
            if not stream_url:
                raise ValueError("No stream URL returned")

            raw_headers = info.get("http_headers") or {}
            headers = {
                "User-Agent": raw_headers.get(
                    "User-Agent",
                    "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36",
                ),
                "Origin": "https://www.youtube.com",
                "Referer": "https://www.youtube.com/",
            }
            resp = {
                "id": req_id,
                "ok": True,
                "data": {
                    "videoId": video_id,
                    "url": stream_url,
                    "headers": headers,
                    "ext": info.get("ext") or "webm",
                    "title": info.get("title") or "",
                    "duration": info.get("duration") or 0,
                },
            }
        except Exception as exc:
            resp = {
                "id": req_id,
                "ok": False,
                "error": str(exc)[:300],
            }
        sys.stdout.write(json.dumps(resp) + "\n")
        sys.stdout.flush()


if __name__ == "__main__":
    main()
