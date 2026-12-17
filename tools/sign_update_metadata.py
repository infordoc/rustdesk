"""Assina o metadata de atualizacao (<pacote>-update.json e .sig) de um release do fork.

O formato e o verificado por verify_custom_update_metadata em src/update_metadata.rs.

Uso:
    python sign_update_metadata.py --seed-file <seed.b64> --print-public-key
    python sign_update_metadata.py --seed-file <seed.b64> --package-id infordesk --release-id 1.5.5-1 \
        --repo infordoc/rustdesk --file infordesk-1.5.5-1-x86_64.exe --out-dir dist
"""
import argparse
import base64
import datetime
import hashlib
import json
import pathlib
import re

from nacl.signing import SigningKey

CONTEXT = b"RustDesk update metadata v1\n"
KEY_ID = "custom-ed25519"
RELEASE_ID_RE = re.compile(r"^\d+\.\d+\.\d+(-\d+)?$")
REPO_RE = re.compile(r"^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$")
NAME_RE = re.compile(r"^[A-Za-z0-9._-]+$")


def load_key(path: str) -> SigningKey:
    seed = base64.b64decode(pathlib.Path(path).read_text(encoding="utf-8").strip())
    if len(seed) != 32:
        raise SystemExit("seed invalida: esperado 32 bytes em base64.")
    return SigningKey(seed)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--seed-file", required=True)
    parser.add_argument("--print-public-key", action="store_true")
    parser.add_argument("--package-id")
    parser.add_argument("--release-id")
    parser.add_argument("--repo")
    parser.add_argument("--file")
    parser.add_argument("--out-dir")
    args = parser.parse_args()

    key = load_key(args.seed_file)
    if args.print_public_key:
        print(base64.b64encode(bytes(key.verify_key)).decode("ascii"))
        return

    for name in ("package_id", "release_id", "repo", "file", "out_dir"):
        if not getattr(args, name):
            raise SystemExit(f"--{name.replace('_', '-')} e obrigatorio.")
    if not NAME_RE.match(args.package_id):
        raise SystemExit("package-id invalido.")
    if not RELEASE_ID_RE.match(args.release_id):
        raise SystemExit("release-id invalido: use X.Y.Z ou X.Y.Z-N.")
    if not REPO_RE.match(args.repo):
        raise SystemExit("repo invalido: use dono/repositorio.")

    artifact = pathlib.Path(args.file)
    if not NAME_RE.match(artifact.name):
        raise SystemExit("nome do arquivo invalido.")
    data = artifact.read_bytes()
    metadata = {
        "schema_version": 1,
        "app": "rustdesk",
        "package_id": args.package_id,
        "version": args.release_id.split("-")[0],
        "release_id": args.release_id,
        "published_at": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "signature_key_id": KEY_ID,
        "artifacts": [
            {
                "platform": "windows",
                "arch": "x86_64",
                "format": "exe",
                "url": f"https://github.com/{args.repo}/releases/download/{args.release_id}/{artifact.name}",
                "file_name": artifact.name,
                "size": len(data),
                "sha256": hashlib.sha256(data).hexdigest(),
            }
        ],
    }
    metadata_bytes = json.dumps(metadata, separators=(",", ":")).encode("utf-8")
    signature = key.sign(CONTEXT + metadata_bytes).signature
    signature_bytes = json.dumps(
        {
            "schema_version": 1,
            "algorithm": "ed25519",
            "key_id": KEY_ID,
            "signature": base64.b64encode(signature).decode("ascii"),
        },
        separators=(",", ":"),
    ).encode("utf-8")

    out_dir = pathlib.Path(args.out_dir)
    out_dir.mkdir(parents=True, exist_ok=True)
    metadata_path = out_dir / f"{args.package_id}-update.json"
    metadata_path.write_bytes(metadata_bytes)
    (out_dir / f"{args.package_id}-update.json.sig").write_bytes(signature_bytes)


if __name__ == "__main__":
    main()
