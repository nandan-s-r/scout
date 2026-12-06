"""Build Scout's production assets and run the browser suite with an isolated local login."""

from functools import partial
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
import os
from pathlib import Path
import subprocess
import tempfile
from threading import Thread

from local_stack import API, ROOT, main as seed, settings


class StaticHandler(SimpleHTTPRequestHandler):
    def log_message(self, *_args):
        pass


def main():
    config = settings()
    web = ROOT / "apps/web"
    with tempfile.TemporaryDirectory(prefix="scout-browser-") as temp:
        state = Path(temp)
        seed(state)
        assets = state / "public"
        env = dict(
            os.environ,
            VITE_SUPABASE_URL=API,
            VITE_SUPABASE_PUBLISHABLE_KEY=config["PUBLISHABLE_KEY"],
        )
        subprocess.run(
            ["npm", "run", "build", "--", "--outDir", str(assets)],
            env=env,
            cwd=web,
            check=True,
        )
        with ThreadingHTTPServer(
            ("127.0.0.1", 0), partial(StaticHandler, directory=assets)
        ) as server:
            thread = Thread(target=server.serve_forever, daemon=True)
            thread.start()
            try:
                subprocess.run(
                    ["npm", "run", "test:browser"],
                    cwd=web,
                    check=True,
                    env=dict(
                        env,
                        SCOUT_WEB_URL=f"http://127.0.0.1:{server.server_port}",
                        SCOUT_LOCAL_API_URL=API,
                        SCOUT_LOCAL_LOGIN=str(state / "login.json"),
                    ),
                )
            finally:
                server.shutdown()
                thread.join()


if __name__ == "__main__":
    main()
