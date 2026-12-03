# Messages Discord de la CI (voir .github/workflows/ios.yml), écrits dans build/discord-00.json, -01… pour curl, dans
# l'ordre d'envoi. ok : IPA prête (jointe au message) ; big : IPA trop lourde pour Discord, lien du run à la place ;
# failed : étape qui a échoué, puis toutes les erreurs en blocs de code, à copier d'un appui long (« Copier le texte »).
import glob
import json
import os
import sys
import time

kind = sys.argv[1]
env = os.environ
title = f"Deezer Lite {env['APP_VERSION']} ({env['GITHUB_RUN_NUMBER']})"
run = f"{env['GITHUB_SERVER_URL']}/{env['GITHUB_REPOSITORY']}/actions/runs/{env['GITHUB_RUN_ID']}"
commit = env.get("COMMIT", "").split("\n")[0][:300]
LIMIT = 2000  # caractères par message Discord
# Durée du build, en petit (texte discret de Discord) sous le premier message ; départ noté par ios.yml.
start = env.get("BUILD_START", "")
took = int(time.time()) - int(start) if start.isdigit() else None
footer = f"\n-# build en {took // 60} min {took % 60:02d} s" if took is not None else ""


def read(path):
    if not os.path.exists(path):
        return ""
    with open(path, encoding="utf-8", errors="replace") as f:
        return f.read().strip()


def blocks(text):
    """Le texte en blocs de code d'au plus LIMIT caractères, coupés entre deux lignes."""
    out, cur = [], []
    room = LIMIT - len("```\n\n```")
    for line in text.splitlines():
        line = line[:room]
        if cur and len("\n".join(cur + [line])) > room:
            out.append(cur)
            cur = []
        cur.append(line)
    if cur:
        out.append(cur)
    return ["```\n" + "\n".join(b) + "\n```" for b in out]


if kind == "ok":
    messages = [f"✅ **{title}** prête\n{commit}"]
elif kind == "big":
    messages = [f"✅ **{title}** prête, mais trop lourde pour Discord : à télécharger ici\n{commit}\n{run}"]
else:
    names = {
        "xcode": "choix de Xcode", "rust": "Rust pour iPhone", "xcodegen": "XcodeGen", "core": "cœur Rust",
        "version": "version de l'app", "project": "projet Xcode", "build": "compilation de l'app", "ipa": "IPA",
        "artifact": "artefact", "discord": "envoi sur Discord",
    }
    steps = json.loads(env.get("STEPS") or "{}")
    failed = [k for k, v in steps.items() if v.get("outcome") == "failure"]
    # Erreurs de compilation de l'app (une par ligne) ; cœur Rust : la fin de son journal (erreurs sur plusieurs lignes).
    errors = read("build/errors.txt")
    if not errors and "core" in failed:
        errors = "\n".join(read("build/core.log").splitlines()[-80:])
    head = f"❌ **{title}** : échec ({', '.join(names.get(k, k) for k in failed) or 'étape inconnue'})\n{commit}\n{run}"
    if errors:
        head += "\nErreurs ci-dessous : appui long sur chaque bloc › Copier le texte."
    messages = [head[: LIMIT - len(footer)]] + blocks(errors)
messages[0] += footer

os.makedirs("build", exist_ok=True)
for old in glob.glob("build/discord-*.json"):
    os.remove(old)
for i, text in enumerate(messages):
    with open(f"build/discord-{i:02d}.json", "w", encoding="utf-8") as f:
        json.dump({"content": text}, f, ensure_ascii=False)
