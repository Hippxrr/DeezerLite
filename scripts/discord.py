# Messages Discord de la CI (voir .github/workflows/ios.yml), écrits dans build/discord-00.json, -01… pour curl, dans
# l'ordre d'envoi. Le premier est une carte (version, build, durée ; titre cliquable vers le run) :
# ok : IPA prête (jointe sous la carte) ; big : IPA trop lourde pour Discord, lien de téléchargement à la place ;
# failed : étape qui a échoué, puis toutes les erreurs en blocs de code, à copier d'un appui long (« Copier le texte » :
# le texte d'une carte, lui, ne se copie pas).
import glob
import json
import os
import sys
import time
from datetime import datetime, timezone

kind = sys.argv[1]
env = os.environ
version = env["APP_VERSION"]
build = env["GITHUB_RUN_NUMBER"]
run = f"{env['GITHUB_SERVER_URL']}/{env['GITHUB_REPOSITORY']}/actions/runs/{env['GITHUB_RUN_ID']}"
LIMIT = 2000  # caractères par message Discord
GREEN, RED = 0x2ECC71, 0xE74C3C

start = env.get("BUILD_START", "")
took = int(time.time()) - int(start) if start.isdigit() else None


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
    return [{"content": "```\n" + "\n".join(b) + "\n```"} for b in out]


def card(title, color, description=None, extra=()):
    fields = [{"name": "Version", "value": version, "inline": True}, {"name": "Build", "value": build, "inline": True}]
    if took is not None:
        fields.append({"name": "Durée", "value": f"{took // 60} min {took % 60:02d} s", "inline": True})
    embed = {
        "title": title,
        "url": run,
        "color": color,
        "fields": fields + list(extra),
        "footer": {"text": "Deezer Lite · build iOS"},
        "timestamp": datetime.now(timezone.utc).isoformat(),
    }
    if description:
        embed["description"] = description
    return {"embeds": [embed]}


if kind == "ok":
    messages = [card("IPA prête", GREEN)]
elif kind == "big":
    ipa = f"build/DeezerLite-{version}.ipa"
    size = f"{os.path.getsize(ipa) / 1_048_576:.1f} Mo" if os.path.exists(ipa) else "?"
    messages = [card("IPA prête", GREEN, f"Trop lourde pour Discord ({size}) : [la télécharger sur GitHub]({run}).")]
else:
    names = {
        "xcode": "Choix de Xcode", "rust": "Rust pour iPhone", "xcodegen": "XcodeGen", "core": "Cœur Rust",
        "version": "Version de l'app", "project": "Projet Xcode", "build": "Compilation de l'app", "ipa": "IPA",
        "artifact": "Artefact", "discord": "Envoi sur Discord",
    }
    steps = json.loads(env.get("STEPS") or "{}")
    failed = [k for k, v in steps.items() if v.get("outcome") == "failure"]
    # Erreurs de compilation de l'app (une par ligne) ; cœur Rust : la fin de son journal (erreurs sur plusieurs lignes).
    errors = read("build/errors.txt")
    if not errors and "core" in failed:
        errors = "\n".join(read("build/core.log").splitlines()[-80:])
    count = len(read("build/errors.txt").splitlines())
    step = {"name": "Étape", "value": ", ".join(names.get(k, k) for k in failed) or "Inconnue", "inline": False}
    note = None
    if errors:
        note = (f"{count} erreur{'s' if count > 1 else ''} ci-dessous." if count else "Fin du journal ci-dessous.") \
            + " Appui long sur un bloc › Copier le texte."
    messages = [card("Build échoué", RED, note, [step])] + blocks(errors)

os.makedirs("build", exist_ok=True)
for old in glob.glob("build/discord-*.json"):
    os.remove(old)
for i, payload in enumerate(messages):
    with open(f"build/discord-{i:02d}.json", "w", encoding="utf-8") as f:
        json.dump(payload, f, ensure_ascii=False)
