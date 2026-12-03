# Message Discord de la CI (voir .github/workflows/ios.yml), écrit dans build/discord.json pour curl.
# ok : IPA prête (jointe au message) ; big : IPA trop lourde pour Discord, lien du run à la place ;
# failed : étape qui a échoué et erreurs de compilation.
import json
import os
import sys

kind = sys.argv[1]
env = os.environ
title = f"Deezer Lite {env['APP_VERSION']} ({env['GITHUB_RUN_NUMBER']})"
run = f"{env['GITHUB_SERVER_URL']}/{env['GITHUB_REPOSITORY']}/actions/runs/{env['GITHUB_RUN_ID']}"
commit = env.get("COMMIT", "").split("\n")[0][:300]

if kind == "ok":
    text = f"✅ **{title}** prête\n{commit}"
elif kind == "big":
    text = f"✅ **{title}** prête, mais trop lourde pour Discord : à télécharger ici\n{commit}\n{run}"
else:
    names = {
        "xcode": "choix de Xcode", "rust": "Rust pour iPhone", "xcodegen": "XcodeGen", "core": "cœur Rust",
        "version": "version de l'app", "project": "projet Xcode", "build": "compilation de l'app", "ipa": "IPA",
        "artifact": "artefact", "discord": "envoi sur Discord",
    }
    steps = json.loads(env.get("STEPS") or "{}")
    failed = [names.get(k, k) for k, v in steps.items() if v.get("outcome") == "failure"] or ["étape inconnue"]
    head = f"❌ **{title}** : échec ({', '.join(failed)})\n{commit}\n{run}"
    errors = ""
    if os.path.exists("build/errors.txt"):
        with open("build/errors.txt", encoding="utf-8", errors="replace") as f:
            errors = f.read().strip()
    # Message limité à 2000 caractères par Discord : la liste complète est aussi jointe en fichier (voir ios.yml).
    room = 2000 - len(head) - 12
    if errors and room > 100:
        cut = errors if len(errors) <= room else errors[: room - 2] + "\n…"
        head += f"\n```\n{cut}\n```"
    text = head

os.makedirs("build", exist_ok=True)
with open("build/discord.json", "w", encoding="utf-8") as f:
    json.dump({"content": text[:2000]}, f, ensure_ascii=False)
