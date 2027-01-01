"""Offline examples for ordered v5 parsing. Never reads speech or runtime logs."""
import json
import random
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]


sys.path.insert(0, str(ROOT / "training"))
from route.examples import examples as route_examples
from messages import voice_messages
from variants import additional


def single(utterance, intent, **args):
    return dict(text=utterance, intents=[dict(name=intent, args=args)])


def new_examples(dev):
    """Separate wording and value banks for additional development examples."""
    def patterns(train, held):
        return (held if dev else train).split("|")

    apps = ({"PowerPoint": "Microsoft PowerPoint", "zoom": "Zoom", "Arc": "Arc", "TextEdit": "TextEdit"}
            if dev else {"Safari": "Safari", "spot if eye": "Spotify", "spotty fi": "Spotify",
                         "whats app": "WhatsApp", "visual studio code": "Visual Studio Code",
                         "V S code": "Visual Studio Code", "chrome": "Google Chrome", "slack": "Slack",
                         "notion": "Notion", "brave": "Brave Browser", "mail": "Mail",
                         "notes": "Notes", "finder": "Finder", "calculator": "Calculator",
                         "discord": "Discord", "teams": "Microsoft Teams", "terminal": "Terminal",
                         "figma": "Figma", "calendar": "Calendar", "preview": "Preview"})
    for spoken, name in apps.items():
        for intent, train, held in [
            ("app.open", "fire up {}|bring {} to the front|get me into {}|pull up {} please|hop over to {}|switch to {}|can we start {}|pop {} open|launch the {} app|put {} on screen|I want {} open|open up {}|go to {}|run {}|load {}|start {}|take me to {}|boot up {}|show me {}|can you get {} going|hey open {}",
             "get {} on my screen|could you open up {}|jump into {}|let me see {}|launch {} for me"),
            ("app.close", "quit {}|close out of {}|exit {}|shut down {}|kill {}|I am done with {}|close the {} app|can you shut {} down|terminate {}|get rid of {}|please close {}|get me out of {}|stop running {}|quit the {} application",
             "exit out of {}|close {} up|I need {} shut down|please quit {} for me"),
        ]:
            for pattern in patterns(train, held):
                yield single(pattern.format(spoken), intent, name=name)
        for pattern in patterns(
            "I said to open {}|don't close {}|no need to start {}|avoid opening {}|I never asked you to launch {}|I was talking about {}|if I open {} what happens|she said open {}|they're using {}|we already closed {}|I just quit {}|are you aware of {}|I will open {} myself|why won't {} open|how can I open {}|we talked about {}|I wish {} was faster|do not launch {}|I didn't mean close {}|tell me about {}|please leave {} alone",
            "I'm going to open {} later|never start {}|we aren't using {} today|I don't want {} opened"):
            text = pattern.format(spoken)
            yield single(text, "ai.query", text=text)

    slots = patterns("Ivory pier|beacon|opal field|forest dusk|Q3-roadmap|bright signals|field_notes|Δelta 17|The Letter|Grain and Salt|report.v2|autumn leaves|river maps|board minutes|hello world|Night Sky|urban gardens|cobalt bay|packet 91|quiet library",
                     "Mariner Two|silt atlas|Pale Oak|Market-03|Crème 45|kitchen plans")
    for slot in slots:
        for intent, key, train, held in [
            ("media.play_song", "title", "play {}|play the song {}|put on {}|play {} on Spotify|queue up {}|play a song called {}|play the track {} please|can you play {} for me|I want to hear {}|let's listen to {}|start playing {}|play me {}|I'd like to hear {}|p lay {}",
             "could I hear {}|play the tune {}|please put on {} for me|listen to {}"),
            ("media.play_playlist", "name", "play playlist {}|put on my {} playlist|play my playlist called {}|start the {} playlist|can you play the playlist {} on Spotify|load playlist {}|play {} playlist|play the playlist named {}",
             "play my {} playlist please|start playlist {} for me|let's hear the playlist {}"),
            ("file.create", "name", "make a file called {}|create {} file|new file {}|create a file named {}|please make file {}|create a new file with the name {}|save a file called {}",
             "can I get a file named {}|make me a new file called {}"),
            ("folder.create", "name", "make a folder named {}|new directory {}|create folder {}|make me a folder called {}|create a new directory named {}|create a folder with name {}",
             "can I get a directory called {}|please make a new folder named {}"),
            ("folder.open", "name", "open folder {}|open my {} folder|go to the {} folder|open the directory {}",
             "bring up folder {}|open the folder named {}"),
        ]:
            for pattern in patterns(train, held):
                yield single(pattern.format(slot), intent, **{key: slot})
        for engine in ("YouTube", "Google", "Bing", "Reddit"):
            for p in patterns("search {e} for {q}|look up {q} on {e}|search for {q} in {e}|search on {e} for {q}|find {q} on {e}|{e} search for {q}|go on {e} and search for {q}|run a search for {q} on {e}",
                              "could you search {e} for {q}|look for {q} on {e} please"):
                yield single(p.format(e=engine, q=slot), "web.search", engine=engine, query=slot)
        for p in patterns("google {}|search for {}|look up {}|search the internet for {}|find {} online|web search {}|look up {} for me|search the web for {}|please google {} for me",
                          "could you look up {} online|search the web for {} please"):
            yield single(p.format(slot), "web.search", engine="Google", query=slot)
        for p in patterns("find my {} file|look in downloads for {}|find the {} document|locate {} in my files|look for {} in finder|search my Mac for {}|show me files named {}|find the folder {}",
                          "show files that mention {}|locate {} in documents"):
            yield single(p.format(slot), "files.search")
        for p in patterns("open the {} project|load my {} project in VS Code|open project {} in Finder",
                          "open my project {} in Terminal"):
            yield single(p.format(slot), "project.open")
    for n in ([8, 22, 71, 93] if dev else [4, 7, 10, 15, 20, 30, 33, 41, 50, 60, 75, 80, 90, 95, 100]):
        for family, nouns in [("volume", ["volume", "sound", "audio", "vol ume", "volum"]),
                              ("display.brightness", ["brightness", "screen brightness", "bright ness", "display brightness"]),
                              ("display.contrast", ["contrast", "con trast"])]:
            for noun in nouns:
                for op, train, held in [
                    ("set", "set {x} to {n} percent|put the {x} at {n}|{x} {n}|turn {x} to {n}|make the {x} {n}|{x} to {n} please|adjust my {x} to {n}|set {x} {n}",
                     "can you get the {x} to {n}|bring {x} to {n} percent"),
                    ("up", "raise the {x} by {n}|increase {x} {n}|bump {x} up by {n}|{x} up {n}|turn up the {x} by {n}|boost {x} {n}|up the {x} {n}",
                     "could you push {x} up {n}|bring the {x} up by {n}"),
                    ("down", "reduce {x} by {n}|lower {x} {n}|{x} down {n}|turn the {x} down by {n}|decrease {x} by {n} percent|drop the {x} by {n}|dial down {x} {n}",
                     "take {x} down {n}|bring the {x} down by {n}"),
                ]:
                    for p in patterns(train, held):
                        intent = family + ("." if family == "volume" else "_") + op
                        yield single(p.format(x=noun, n=n), intent, **{"level" if op == "set" else "by": n})
    for label, train, held in [
        ("volume.up", "louder|more sound|pump it up|make it louder|turn it up|raise the volume|crank it up|bump up the audio","a bit louder please|boost the sound"),
        ("volume.down", "quieter|turn it down|lower the sound|make it softer|less volume|turn it down a little|a little quieter|dial it down","a bit softer please|ease off the volume"),
        ("display.brightness_up", "make it brighter|brighten the screen|increase the brightness|more brightness|screen brighter","lighten my display"),
        ("display.brightness_down", "make it darker|dim the screen|lower screen brightness|dim it|please dim my display|make it dimmer","this screen needs to be dimmer"),
        ("volume.mute", "silence everything|mute|mute it|mute the speakers|go silent|sound off|cut the sound|kill the sound|mute my mac","turn the speakers off"),
        ("volume.unmute", "un mute|unmute it|restore sound|turn sound back on|bring the audio back|unmute|sound on","un silence the speakers"),
        ("media.next","next|next song|skip it|skip track|go forward a track|skip this one|play the next track","play whatever is next"),
        ("media.previous","previous|go back a track|previous song|play the last song|back one track","go back to the previous track"),
        ("media.pause","pause|pause it|paws the music|stop the music|stop playing|pause playback|pause Spotify|hold the music","put the song on pause"),
        ("media.play","play|play music|resume it|resume playback|play some music|play a song|continue the music|unpause|start the music","keep the music going"),
        ("media.play_liked","play liked songs|play my favorites|play liked tracks|play the liked playlist|play my like songs","play all the songs I've liked"),
        ("media.shuffle","shuffle|shuffle my music|shuffle those songs|shuffle my playlist|turn shuffle off|shuffle on|don't shuffle","can you enable shuffle"),
        ("info.time","what time is it|time now|tell me the time|time please|the time|current time","what's the time now"),
        ("info.date","date today|what day is it|today's date|current date|tell me the date","what's the date now"),
        ("info.battery","what's my charge|how much battery is left|battery level|remaining charge|battery status","how much battery do I have"),
        ("info.volume","check volume|what is the volume|how loud is it|current volume level","how high is the volume"),
        ("info.brightness","current brightness|how bright is my screen|check my brightness level","what's the brightness set at"),
        ("info.wifi","wifi status|check wi fi|which network am I on|am I connected to wifi","how's my wifi"),
        ("info.bluetooth","check bluetooth|bluetooth status|what bluetooth devices are connected","is bluetooth switched on"),
    ]:
        for p in patterns(train, held):
            args = {"by": 10} if label.endswith((".up", ".down", "_up", "_down")) else {}
            prefixes = ("could you ",) if dev else ("", "please ", "hey jarvis ", "um ", "can you ")
            for prefix in prefixes:
                yield single(prefix + p, label, **args)


def key(text):
    return " ".join(re.findall("[a-z0-9]+", text.lower()))


def build():
    rng = random.Random(8039)
    train, dev = {}, {}
    for f in sorted((ROOT / "dataset").glob("train*.jsonl")):
        for line in f.read_text().splitlines():
            row = json.loads(line)
            if row["intents"]:
                (dev if rng.random() < .085 else train)[key(row["text"])] = {
                    "text": row["text"], "intents": row["intents"]}
    for dest, held in [(train, False), (dev, True)]:
        for row in route_examples(held):
            if row["label"] == "ignore" and "shuffle" not in row["text"]:
                dest.setdefault(key(row["text"]), single(row["text"], "ai.query", text=row["text"]))
        for row in additional(held, single):
            dest[key(row["text"])] = row
        for row in new_examples(held):
            dest[key(row["text"])] = row
        for row in voice_messages(held, single):
            # Easy, uniform rows would make the confidence scale too generous.
            dest[key(row["text"])] = dict(row, extra=True) if held else row
    dev = {k: v for k, v in dev.items() if k not in train}
    # Fresh compositions check order and confidence decay across steps.
    pool = [r for r in dev.values() if len(r["intents"]) == 1 and not r.get("extra") and r["intents"][0]["name"] != "ai.query"]
    for _ in range(350):
        picks = rng.sample(pool, rng.choice([2, 2, 3, 4, 5]))
        text = rng.choice([" and then ", " then ", ", ", " and "]).join(r["text"] for r in picks)
        if key(text) not in train:
            dev[key(text)] = dict(text=text, intents=[p["intents"][0] for p in picks])
    # Natural short steps complement the deliberately difficult chains above.
    # Split by phrase before mixing and keep whole templates out of fitting.
    direct = [row for row in pool if len(row["text"].split()) <= 6
              and re.match(r"^(open|launch|close|quit|play|mute|unmute|set|show|turn|check|pause|resume|find|search|create|what|raise|lower|count|list) ", row["text"],re.I)]
    for _ in range(450):
        parts = rng.sample(direct, rng.choice([2, 3, 4]))
        text = rng.choice([" and then ", " then ", ", ", " and "]).join(r["text"] for r in parts)
        if key(text) not in train:
            dev[key(text)] = dict(text=text, intents=[p["intents"][0] for p in parts])
    return list(train.values()), list(dev.values())
