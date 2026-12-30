"""Écrit d'où vient chaque nouveau membre du serveur Discord, en réponse à l'annonce d'arrivée : l'app ou Discord.

Discord ne dit pas quel lien a servi : on compare le nombre d'utilisations de chaque lien à celui du passage d'avant, gardé
dans la description du salon. Lancé par .github/workflows/discord-joins.yml ; essai des règles : python discord_joins.py test
"""
import json
import os
import re
import sys
import time
import urllib.error
import urllib.request

GUILD = "1586561596933673002"
CHANNEL = "1587928224610918450"
APP_INVITE = "rqD8pPm49Q"  # le lien du bouton de l'app (UpdateCheck.swift) ; tous les autres : Discord
TOPIC = "Who joined, and from where. Total: {} from the app, {} from Discord."
JOIN, WAIT = 7, 30 * 60


def api(method, path, body=None):
    for _ in range(5):
        request = urllib.request.Request(
            "https://discord.com/api/v10" + path,
            None if body is None else json.dumps(body).encode(),
            {"Authorization": "Bot " + os.environ["DISCORD_BOT_TOKEN"].strip(), "Content-Type": "application/json",
             "User-Agent": "DiscordBot (https://github.com/Hippxrr/DeezerLite, 1.0)"},
            method=method)
        try:
            with urllib.request.urlopen(request, timeout=20) as answer:
                return json.loads(answer.read() or "null")
        except urllib.error.HTTPError as e:
            if e.code != 429:
                raise
            time.sleep(float(e.headers.get("Retry-After") or 1) + 0.5)
    raise SystemExit("Discord demande d'attendre")


def origin(app, other, joins, waited):
    """Provenance des `joins` arrivées, d'après les utilisations en plus ; None : attendre le prochain passage."""
    app, other = max(app, 0), max(other, 0)  # lien expiré ou supprimé : son compte disparaît
    if app + other < joins and not waited:
        return None  # arrivée juste après la lecture des liens
    if app and not other:
        return "📱 from **the app**"
    if other and not app:
        return "💬 from **Discord**"
    return "❔ from the app or Discord, not sure"  # les deux à la fois : ne pas deviner


def main():
    uses = {i["code"]: i["uses"] for i in api("GET", f"/guilds/{GUILD}/invites")}  # avant les messages (voir `origin`)
    app = uses.pop(APP_INVITE, 0)
    other = sum(uses.values())
    channel = api("GET", f"/channels/{CHANNEL}")
    messages = api("GET", f"/channels/{CHANNEL}/messages?limit=100")
    before = re.search(r"(\d+) from the app, (\d+) from Discord", channel.get("topic") or "")
    if before:
        done = {(m.get("message_reference") or {}).get("message_id") for m in messages}
        joins = [m for m in messages if m["type"] == JOIN and not m["author"].get("bot") and m["id"] not in done]
        if joins:
            newest = max(int(m["id"]) for m in joins)
            waited = time.time() - ((newest >> 22) / 1000 + 1420070400) > WAIT
            text = origin(app - int(before[1]), other - int(before[2]), len(joins), waited)
            if text is None:
                return
            for m in reversed(joins):
                api("POST", f"/channels/{CHANNEL}/messages",
                    {"content": text, "message_reference": {"message_id": m["id"]}, "allowed_mentions": {"parse": []}})
    topic = TOPIC.format(app, other)
    if topic != channel.get("topic"):
        api("PATCH", f"/channels/{CHANNEL}", {"topic": topic})


def test():
    assert "the app" in origin(1, 0, 1, False) and "Discord" not in origin(1, 0, 1, False)
    assert "the app" not in origin(0, 2, 2, False)
    assert "not sure" in origin(1, 1, 2, False)
    assert "the app" in origin(1, -3, 1, False) and "not sure" not in origin(1, -3, 1, False)
    assert origin(0, 0, 1, False) is None and origin(1, 0, 2, False) is None
    assert "not sure" in origin(0, 0, 1, True)
    print("ok")


if __name__ == "__main__":
    test() if sys.argv[1:] == ["test"] else main()
