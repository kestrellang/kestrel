"""Exercise actual Flock requests without contacting the production registry.

Run with python3 lang/flock/tests/analytics.py after building kestrel.
Only a disposable copy of the CLI is compiled with a loopback registry URL.
"""
import hashlib
import io
import os
from pathlib import Path
import shutil
import subprocess
import tarfile
import tempfile
import threading
from http.server import HTTPServer

from fake_registry import Handler, archives

events = []


class Capture(Handler):
    def do_GET(self):
        events.append((self.path, self.headers.get("X-Flock-Analytics")))
        super().do_GET()


def archive(name, deps):
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w:gz") as tar:
        manifest = f'[package]\nname = "{name}"\nversion = "1.0.0"\n[dependencies]\n{deps}'
        for path, content in [("./flock.toml", manifest), ("./src/lib.ks", f"module {name}\n")]:
            entry = tarfile.TarInfo(path)
            entry.size = len(content)
            tar.addfile(entry, io.BytesIO(content.encode()))
    archives["demo", name, "1.0.0"] = buf.getvalue()


def check(tmp, url):
    repo = Path(__file__).resolve().parents[3]
    lang = tmp / "lang"
    lang.mkdir()
    for package in (repo / "lang").iterdir():
        if package.name != "flock":
            (lang / package.name).symlink_to(package)
    (tmp / "target").symlink_to(repo / "target")
    flock = lang / "flock"
    shutil.copytree(repo / "lang/flock/src", flock / "src")
    shutil.copy(repo / "lang/flock/bootstrap.sh", flock)
    store = flock / "src/store.ks"
    store.write_text(store.read_text().replace("https://registry.kestrel-lang.com", url))
    subprocess.run(["bash", flock / "bootstrap.sh"], check=True)
    env = dict(HOME=str(tmp), PATH=os.environ["PATH"], KESTREL=str(repo / "target/release/kestrel"))
    (tmp / "flock.toml").write_text('[package]\nname = "test"\nversion = "1.0.0"\n[dependencies]\n"demo/top" = "1.0.0"\n')
    (tmp / "src").mkdir()
    (tmp / "src/main.ks").write_text("module demo\n@main func main() {}\n")
    archive("top", '"demo/leaf" = "1.0.0"')
    archive("leaf", "")

    def run(**flags):
        events.clear()
        subprocess.run([flock / "flock", "tree"], env={**env, **flags}, cwd=tmp, check=True)
        assert all(header is None for path, header in events if not path.endswith("/download"))
        return [header for path, header in events if path.endswith("/download")]

    cache = tmp / ".flock/packages"
    seed = tmp / ".flock/analytics-seed"
    assert run(FLOCK_ANALYTICS="0") == ["off", "off"]
    assert not seed.exists()
    shutil.rmtree(cache)
    direct, indirect = [h.split() for h in run()]
    assert direct[-2:] == ["direct", "local"]
    assert indirect[-2:] == ["transitive", "local"]
    assert direct[1] == indirect[1] == hashlib.sha256(seed.read_bytes()).hexdigest()
    assert seed.stat().st_mode & 0o077 == 0
    assert direct[4] != "-" and direct[5] != "-"
    assert run() == []
    shutil.rmtree(cache)
    ci = run(CI="true")
    assert ci[0].split()[1] == direct[1] and ci[0].endswith("direct ci")
    shutil.rmtree(cache)
    assert run(DO_NOT_TRACK="1") == ["off", "off"]
    shutil.rmtree(cache)
    (tmp / ".flock/config.toml").write_text('[registry]\nurl = "' + url.replace("127.0.0.1", "localhost") + '"\n')
    (tmp / "flock.lock").unlink()
    assert run() == [None, None]
    print("Download analytics checks passed")


if __name__ == "__main__":
    with HTTPServer(("127.0.0.1", 0), Capture) as server, tempfile.TemporaryDirectory() as temp:
        threading.Thread(target=server.serve_forever, daemon=True).start()
        check(Path(temp).resolve(), f"http://127.0.0.1:{server.server_port}")
        server.shutdown()
