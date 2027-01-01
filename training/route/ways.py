"""Made-up requests for Scout's second question: for the assistant, for both in turn, or for Jarvis alone."""
import random
import re

from examples import examples

WAYS = ["assistant", "both", "direct"]
STEPS = ("open {app}|launch {app}|go to {site}|open {site}|switch to {app}|bring up {app}|start {app}|open a new tab|go to the next tab|go to the previous tab|go back|reload the page|"
         "scroll down|scroll up a bit|scroll to the top|go to the bottom|search for {topic}|google {topic}|search youtube for {topic}|search amazon for {topic}|look up {topic}|pause the music|skip this song|"
         "turn the volume down|mute the sound|make the screen brighter|put this window on the left|make this full screen|show the desktop|open settings|open my {folder} folder|zoom in|close this tab|minimise this").split("|")
TASKS = ("tell me what {it} says|explain {it}|summarise {it}|find a good {topic}|find me something about {topic}|look for {topic}|write a note about {topic}|write a short text on {topic}|make a list of {topic}|pick the best one|"
         "choose the cheapest|compare the first two|compare {topic} and {topic2}|read me the first result|read it out|check if anything is new|check whether {it} is right|see if there is {topic}|tell me which one is better|"
         "help me with {topic}|show me where the button is|point at the menu|circle the important part|draw an arrow to {it}|translate {it}|click the one about {topic}|play the most popular one|open the best one|work out the total|"
         "find out when {topic} starts|plan a day around {topic}|draft a reply|answer the last question|fill in the form|tell me what changed|explain why it failed|make a table of {topic}|look at the chart and describe it|"
         "see if i am free on {day}|check if {person} wrote back|make a slide about {topic}|plan a route to the {place}|find a {place} that is still open|write a friendly message to {person}|find something relaxing to listen to|look for photos of {topic}|find a discussion about {topic}|read me the newest one|add a reminder for {day}|write down three ideas for {topic}|"
         "suggest a better name|count how many there are|figure out what is wrong|give me three ideas|recommend something|decide which one fits").split("|")
ALONE = ("if {task}, {step}|when it is finished, {step} and {task}|before you {step}, {task}|unless it is late, {step} and {task}|{task} and then {step}|first {task}, then {step}|don't {step}, {task} instead|should i {step} or {step2}|"
         "how do i {step} and {step2}|what happens when i {step}|why does it {step} every time|i tried to {step} and it failed, what now|teach me how to {step}|is it better to {step} or to {step2}|{task}|can you {task}|please {task}|"
         "{task} and {task2}|open whichever one is newest and {task}|open the one about {topic} and {task}|explain how to {step}|write a guide that says {step} and {step2}|start with the easy part and {task}|play the part of a judge and {task}|"
         "go through the list and {task}|go over the plan and {task}|open up about {topic} and {task}|close to the end it is wrong, {task}|look around and {task}").split("|")
FILL = dict(day="monday|friday|the weekend|tomorrow evening".split("|"), person="sam|maya|the team|my sister".split("|"), place="bakery|station|library|garage|dentist".split("|"),
            app="safari|chrome|brave|notes|mail|spotify|finder|calendar|slack|whatsapp|maps|xcode|photos|vs code|messages".split("|"),
            site="youtube|gmail|github|reddit|wikipedia|amazon|google maps|netflix".split("|"), folder="downloads|documents|pictures".split("|"),
            it="this page|the first story|the error|this chart|the last message|it|the next part|this paragraph|the article".split("|"),
            topic="desk lamps|running shoes|a recipe|the match|train tickets|garden tools|jazz|the weather|bread|an old bridge|guitar lessons|a quiet laptop|history|a birthday gift|cheap flights|wool socks|chess openings|tax rules".split("|"))
JOINS = [" and ", " and ", " and ", " and then ", " then ", ", then ", ", ", " and also ", ". ", " after that "]


def ways():
    rng, rows = random.Random(77), {}

    def fill(text):
        values = {key: rng.choice(FILL[key.rstrip("2")]) for key in ("app", "site", "folder", "it", "topic", "topic2", "day", "person", "place")}
        return text.format(**values)

    def step():
        return fill(rng.choice(STEPS))

    def task():
        return fill(rng.choice(TASKS))

    def polite(text):
        return rng.choice(["", "", "", "please ", "can you ", "okay ", "could you ", "hey ", "now "]) + text + rng.choice(["", "", "", " please", " for me", " now"])

    for _ in range(9000):
        rows.setdefault(polite(step() + rng.choice(JOINS) + task()), "both")
    for _ in range(1500):
        rows.setdefault(polite(step() + rng.choice([", ", " and ", ", then "]) + step() + " and " + task()), "both")
    for _ in range(3000):
        rows.setdefault(polite(step()), "direct")
        rows.setdefault(polite(step() + rng.choice(JOINS) + step()), "direct")
    for _ in range(9000):
        text = rng.choice(ALONE).replace("{task}", task()).replace("{task2}", task()).replace("{step}", step()).replace("{step2}", step())
        rows.setdefault(polite(fill(text)), "assistant")
    single = [r for r in examples() if r["label"] not in ("ignore", "prompt", "search_unclear")]
    rng.shuffle(single)
    for row in single[:14000]:
        joined = re.search(r"\b(?:and|then|after|before|when|if|unless|first)\b", row["text"])
        if row["label"] == "assistant" and joined:
            continue
        rows.setdefault(row["text"], "assistant" if row["label"] == "assistant" else "direct")
    return [dict(text=text, front_kind="unknown", way=way) for text, way in rows.items()]
