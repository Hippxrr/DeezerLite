# Messages Discord de la CI (voir .github/workflows/ios.yml), écrits dans build/discord-00.json, -01… pour curl, dans
# l'ordre d'envoi. Le premier est une carte (version, build, durée ; titre cliquable vers le run) :
# (build d'une release : carte bleue)
# ok : IPA prête, jointe en bas de la carte ; big : IPA trop lourde pour Discord, lien de téléchargement à la place ;
# nomac : build jamais démarré, faute de Mac libre chez GitHub, même relancé (voir relance.yml) ;
# failed : étape qui a échoué, puis toutes les erreurs en blocs de code, à copier d'un appui long (« Copier le texte » :
# le texte d'une carte, lui, ne se copie pas).
# La carte est un seul bloc (composants de Discord, envoyés avec `?with_components=true`) : l'IPA y est en bas, dans le
# cadre. Avant, une carte classique, avec l'IPA à part (jointe au même message, Discord la mettait au-dessus). Celle-ci
# est gardée en secours dans build/secours.json, si Discord refuse le bloc.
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
GREEN, RED, BLUE = 0x2ECC71, 0xE74C3C, 0x3498DB
COMPONENTS_V2 = 1 << 15  # drapeau du message : composants seulement (ni texte ni carte classique à côté)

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


def infos():
    pairs = [("Version", version), ("Build", build)]
    if took is not None:
        pairs.append(("Durée", f"{took // 60} min {took % 60:02d} s"))
    return pairs


def card(title, color, description=None, extra=(), ipa=None):
    """Un seul cadre, barre de couleur à gauche : titre, infos, texte, puis l'IPA (fichier envoyé en `files[0]`) et
    l'heure en bas."""
    lines = [f"### [{title}]({run})", " · ".join(f"**{k}** {v}" for k, v in infos())]
    lines += [f"**{k}** {v}" for k, v in extra]
    if description:
        lines.append(description)
    inside = [{"type": 10, "content": "\n".join(lines)}]
    if ipa:
        inside += [{"type": 14}, {"type": 13, "file": {"url": f"attachment://{ipa}"}}]
    inside.append({"type": 10, "content": f"-# Deezer Lite · build iOS · <t:{int(time.time())}:f>"})
    payload = {"flags": COMPONENTS_V2, "components": [{"type": 17, "accent_color": color, "components": inside}]}
    if ipa:
        payload["attachments"] = [{"id": 0, "filename": ipa}]
    return payload


def legacy(title, color, description=None, extra=()):
    """Carte classique (secours), sans l'IPA."""
    fields = [{"name": k, "value": v, "inline": True} for k, v in infos()]
    fields += [{"name": k, "value": v, "inline": False} for k, v in extra]
    embed = {
        "title": title,
        "url": run,
        "color": color,
        "fields": fields,
        "footer": {"text": "Deezer Lite · build iOS"},
        "timestamp": datetime.now(timezone.utc).isoformat(),
    }
    if description:
        embed["description"] = description
    return {"embeds": [embed]}


# Build réussi : la carte, bleue pour une release (étiquette « vX.Y.Z »).
ready = ("IPA prête", GREEN)
if env.get("GITHUB_REF_TYPE") == "tag":
    ready = (f"Nouvelle release : Deezer Lite {version}", BLUE)

if kind == "ok":
    args = ready
    first = card(*args, ipa=f"DeezerLite-{version}.ipa")
elif kind == "big":
    ipa = f"build/DeezerLite-{version}.ipa"
    size = f"{os.path.getsize(ipa) / 1_048_576:.1f} Mo" if os.path.exists(ipa) else "?"
    args = (*ready, f"Trop lourde pour Discord ({size}) : [la télécharger sur GitHub]({run}).")
    first = card(*args)
elif kind == "nomac":
    args = ("Build non démarré", RED, f"Aucun Mac libre chez GitHub (essai {env['GITHUB_RUN_ATTEMPT']}) : le code n'est pas en cause.\n"
            f"[Relancer le build]({run}) : **Re-run jobs** › **Re-run failed jobs**.")
    first = card(*args)
else:
    names = {
        "tag": "Étiquette de la release",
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
    step = ("Étape", ", ".join(names.get(k, k) for k in failed) or "Inconnue")
    note = None
    if errors:
        note = (f"{count} erreur{'s' if count > 1 else ''} ci-dessous." if count else "Fin du journal ci-dessous.") \
            + " Appui long sur un bloc › Copier le texte."
    args = ("Build échoué", RED, note, [step])
    first = card(*args)

messages = [first] + (blocks(errors) if kind == "failed" else [])

os.makedirs("build", exist_ok=True)
for old in glob.glob("build/discord-*.json"):
    os.remove(old)
for i, payload in enumerate(messages):
    with open(f"build/discord-{i:02d}.json", "w", encoding="utf-8") as f:
        json.dump(payload, f, ensure_ascii=False)
with open("build/secours.json", "w", encoding="utf-8") as f:
    json.dump(legacy(*args), f, ensure_ascii=False)
