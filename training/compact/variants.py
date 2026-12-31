"""Original spoken variations. Keep held-out wording and values separate."""
from itertools import product


def additional(dev, single):
    def bank(train, validation):
        return (validation if dev else train).split("|")

    amounts = [12, 59] if dev else [6, 14, 25, 32, 55, 70, 85]
    for family, nouns in [
        ("volume", bank("speaker volume|audio output|sound level|loudness|speaker level|output volume|system audio|volume level|vol you me|wall yum|value me|vol yume|speakers", "speaker loudness|audio level|sound output")),
        ("display.brightness", bank("panel brightness|backlight|screen illumination|brightness level|monitor brightness|screen light|display backlight|bright nest|brite ness|brightnis", "screen backlight|panel illumination|bright miss")),
        ("display.contrast", bank("picture contrast|screen contrast|display contrast|contrast level|panel contrast|monitor contrast|con trust|con traste|kontrast", "contrast setting|screen's contrast|con trass")),
    ]:
        for op, forms in [
            ("set", bank("put my {x} on {n}|leave the {x} at {n}%|bring {x} to {n}|i'd like {x} set at {n}|target {n} for {x}|slide the {x} to {n} percent|{x} should be {n}|move {x} to {n}|dial {x} to {n}|hold {x} at {n}", "could we have {x} at {n}|take my {x} to {n}")),
            ("up", bank("push {x} up {n}|nudge the {x} up {n} points|crank up my {x} {n}|raise {x} {n}|give {x} another {n}|{n} more on the {x}|boost {x} by {n}|bump the {x} by {n} percent|lift {x} {n}|take {x} higher by {n}", "kick my {x} up {n}|give the {x} a {n} point boost")),
            ("down", bank("cut {x} by {n}|pull {x} down {n}|back off the {x} by {n}|take {n} off {x}|{x} lower by {n}|dial back {x} {n}|bring down my {x} by {n}|reduce {x} {n} points|knock {n} off {x}|drop {x} by {n}", "shave {n} off my {x}|decrease the {x} {n}")),
        ]:
            name = family + ("." if family == "volume" else "_") + op
            for noun, n, pattern in product(nouns, amounts, forms):
                yield single(pattern.format(x=noun, n=n), name, **{"level" if op == "set" else "by": n})
        for noun in nouns:
            label = "info." + family.split(".")[-1]
            for p in bank("where is my {} at|how high is the {}|what is {} set to|check the current {}|give me a reading on the {}|tell me my {}|read out the {}|what's my {}", "could you report my {}|what level is {} at"):
                yield single(p.format(noun), label)
            for direction, forms in [
                ("up",bank("nudge {} up|give the {} a boost|a little more {}|raise my {} a notch|{} up a bit|increase the {} slightly|push up that {}", "a touch more {}|bump up that {}")),
                ("down",bank("bring {} down a bit|dial back the {}|decrease {} slightly|less {} please|a little lower on the {}|turn my {} down a notch", "reduce my {} just a bit|ease up on the {}"))]:
                for pat in forms:
                    yield single(pat.format(noun), family + ("." if family == "volume" else "_") + direction, by=10)

    for label, train, valid in [
        ("media.pause","freeze playback|hold that tune|stop the track|silence the music|pause whatever is on|put playback on hold|halt the player|hit the pause button|paws playback|freeze the music|pause the tunes","halt that song|pause the current audio"),
        ("media.play","get playback going again|carry on with the music|keep the tunes going|unpause that track|resume the tunes|restart playback|continue where you left off|resume the player|let the music roll|play it again","let the track run|keep this playing"),
        ("media.previous","one track earlier|last track|previous tune|take me back a song|rewind one song|go back to the last tune|skip backward|jump back a song|back up a track|play what was on before","return to the previous song|replay the preceding track"),
        ("media.next","skip forward|skip ahead one track|move to the following tune|next tune|jump ahead|go forward one song|play the one after this|another track|advance to the next song|move on to the next one","jump forward a song|play the next tune"),
        ("media.play_liked","play my hearted tracks|put on my liked songs|let's hear my favourite songs|spin the songs i liked|start the liked songs collection|start my favourite tracks","put on my saved music|start my likes"),
        ("media.shuffle","mix up the queue|play in random order|switch shuffle mode off|shuffle the tracks|mix the songs up|disable shuffle mode|turn shuffle playback on|turn off shuffle mode","randomize playback|turn shuffle mode on"),
        ("volume.mute","silence all audio|make the mac silent|cut the audio|kill my sound|mute speakers|shush the speakers|mute the output|go quiet|no sound|mute the laptop|mewt speakers|turn the audio off|turn off the speakers|mute the system","silence my mac|shut off the audio"),
        ("volume.unmute","sound back on|restore the audio|unmute the speakers|un mute speakers|turn my sound back on|i want the sound back|bring the speakers back|undo mute|switch the audio back on|stop muting|restore audio output|enable the sound","turn sound on again|unsilence the speakers"),
        ("info.battery","battery percentage|what's left in the battery|how much charge remains|battery life remaining|read my battery percentage|how much juice is left|charge status|bat tree level|battery check|is the laptop charging","how full is the battery|how much power remains"),
        ("info.time","give me the local time|what does the clock say|what's the hour|read me the clock|time check|tell me the current time|how late is it|what time have you got","what's the clock showing|give me a time check"),
        ("info.date","give me today's date|date check|what's today's date|what is the date today|tell me the calendar date","read out today's date"),
        ("info.wifi","what wifi is this|tell me the network name|wi fi connection status|which wireless network am i connected to|what's my ssid|check wireless connectivity","which wifi network are we on"),
        ("info.bluetooth","are any bluetooth devices connected|list my bluetooth devices|blue tooth status|what's connected via bluetooth|is bluetooth enabled","check the bluetooth connection"),
        ("display.brightness_up","lighten the screen|make it less dim|more light on the display|brighten things up|make my monitor brighter|turn the backlight up|brighten up the display","i need a brighter monitor"),
        ("display.brightness_down","make it less bright|tone down the screen|make the display dimmer|darken my monitor|dim the backlight a bit|reduce screen glare|the screen is too bright","take the glare off the display"),
        ("volume.up","make the speakers louder|more sound|make it a touch louder|speak up a bit|make it less quiet|give me more volume|louder please","turn the sound a little higher"),
        ("volume.down","make the audio softer|quieter please|too loud|not so loud|a touch quieter|keep it quieter|turn down the speakers","make it a little less loud"),
    ]:
        for pattern, prefix in product(bank(train, valid), ["please ", ""] if dev else ["", "jarvis ", "can you ", "hey please "]):
            args = dict(by=10) if label.endswith(("up","down")) else {}
            yield single(prefix+pattern, label, **args)

    apps = {"Signal":"Signal","Obsidian":"Obsidian","Keynote":"Keynote","zoom":"Zoom","Telegram":"Telegram",
            "apple music":"Music","Sublime Text":"Sublime Text","Google Chrome":"Google Chrome","activity monitor":"Activity Monitor",
            "brave browser":"Brave Browser","spotty pie":"Spotify","suh fari":"Safari","what sap":"WhatsApp",
            "fire fox":"Firefox","ex code":"Xcode","mayl":"Mail","dis cord":"Discord","slack":"Slack","notion":"Notion"}
    for app, name in apps.items():
        for label, forms in [
            ("app.open",bank("let's get {} running|wake up {}|summon {}|spin up {}|switch me over to {}|get {} on my display|pop open {}|pop into {}|boot {}|bring {} up|start up {}|fire {} up|put me in {}|make {} active|oh pen {}|open {} for me|please launch {} now|can we bring up {}|surface {}|get {} in front|toss {} on screen","get me over to {}|bring {} front and center|start {} up please")),
            ("app.close",bank("wind down {}|close down {}|get {} off my screen|give {} a rest|ditch {}|end {}|shut {} down|leave {}|stop {}|get out of {}|quit {} for me|close {} now|let's exit {}|clothes {}|shut off {}|kill the {} app|take {} off the screen","please terminate {}|close out {}|i'm finished with {}")),
        ]:
            for p in forms:
                yield single(p.format(app), label, name=name)
        for p in bank("skip opening {}|keep {} closed|leave {} running|later we can open {}|he was using {}|my colleague opened {}|i've got {} open|we could close {} tomorrow|{} is open already|i thought {} was closed|{} is slow today|i use {} for work|the {} window is open|someone was talking about {}|i would open {} myself|i opened {} yesterday|we discussed closing {}|when you open {} it freezes|i wonder if {} is running", "they wanted {} closed|i am using {}"):
            text = p.format(app)
            yield single(text,"ai.query",text=text)
    for engine in ("Wikipedia","GitHub","Amazon","DuckDuckGo","YouTube","Reddit","Bing","Google","Google Maps","Twitter"):
        for query in bank("vintage posters|coffee grinders|rust tutorials|southern lights|orchid care|river delta|map of france|running shoes", "polar expedition|cold brew methods"):
            for pat in bank("search {} for {}|look on {} for {}|find me {1} on {0}|look up {1} via {0}|search for {1} using {0}|{0} search for {1}|find {1} in {0}", "find {1} on {0} please|check {0} for {1}"):
                yield single(pat.format(engine,query),"web.search",engine=engine,query=query)
    for query in bank("a laptop under 40000|a bus to Delhi|a ticket to Mumbai|a nearby restaurant|a train to Pune|an affordable smartphone|a desk fan|a used bike|a camera below 200|reviews of budget phones", "a hotel for tonight|cheap guitar strings"):
        yield single("find me "+query,"web.search",engine="Google",query=query)
    for pane in bank("bluetooth|sound|wifi|display|network|privacy|keyboard|accessibility|trackpad|notifications|battery|storage|mouse","microphone|general"):
        for pat in bank("bring up {} settings|go into {} preferences|take me to the {} pane|show me the {} settings panel|pop open the {} preferences|jump to {} settings|open {} settings for me","let me see {} settings|head to {} preferences"):
            yield single(pat.format(pane),"settings.open")
    for name, templates in [
        ("app.new_tab",bank("pop open a new tab in {}|give me a fresh {} tab|create another tab in {}|open a blank tab in {}|new tab in {}|launch another tab in {}","start a new tab inside {}")),
        ("app.new_window",bank("spin up another window in {}|bring up a new {} window|make a fresh window for {}|new window in {}|create a separate window in {}|launch a new {} window","start up a fresh window in {}")),
        ("project.open",bank("bring up my fuchsia project in {}|let me see the summit workspace in {}|load my project riverside in {}|switch to the ice-cap project in {}","take me to the anchor project in {}")),
    ]:
        for target, pattern in product(bank("Finder|Terminal|Chrome|Brave|Visual Studio Code","VS Code|Google Chrome"),templates):
            yield single(pattern.format(target),name)
    for pkg in bank("wget|ffmpeg|ripgrep|fzf|tree|python|jq|tmux","ag|rust"):
        for form in bank("fetch {} using brew|install {} with homebrew|get {} from homebrew|grab {} via brew|brew install {} please|preview installing {}|install {} through brew|please add {} with brew|can we install {} via homebrew","get {} through brew|download {} via homebrew"):
            yield single(form.format(pkg),"install.preview",package=pkg,source="homebrew")
    for folder in bank("downloads|desktop|pictures|music|documents|movies","downloads|desktop|documents"):
        for pat in bank("go to my {} folder|open {}|open the {} folder|take me to {}|open {} folder please|pull up {}|show me the {} directory|open my {} folder","go into {} folder|open the folder {}"):
            yield single(pat.format(folder),"folder.open", name=folder)
        for pat in bank("open my newest file in {}|open the last saved file in {}|open the latest file inside {}|open the newest file from {}|open the most recent file in {}|launch the most recent file in {}","open the freshest file in {}"):
            yield single(pat.format(folder),"file.open_latest",folder=folder)
        for op, pats in [
            ("countFolders","tally up folders in {}|give me the folder count in {}|count directories under {}"),
            ("totalSize","what is the combined size of files within {}|how much room do files occupy in {}|disk usage of all files in {}"),
            ("listFolders","list every subdirectory inside {}|which folders are in {}|show all subfolders in {}"),
            ("largest","find the largest file in {}|which file takes the most space in {}|what is the heaviest file in {}"),
            ("newest","which file was saved last in {}|newest file in {}|what is the most recent file in {}"),
            ("oldest","which file has been in {} the longest|what is the earliest file in {}"),
        ]:
            p=pats.split("|")
            for pat in p[-1:] if dev else p[:-1]:
                yield single(pat.format(folder),"files.query",op=op,folder=folder,ext="")
    for slot in bank("yellow stones|The Bird|river song|golden fields|indie beats|Great Lakes|salt water|Blue Crab","Polar light|Metro stop"):
        for form in bank("play list {}|play play list {}|play my play list {}|shuffle-free playlist {}|put on the playlist {}","put my playlist {} on"):
            yield single(form.format(slot),"media.play_playlist",name=slot)
        for form in bank("cue up {}|spin the track {}|play {} on spot if eye|play the song {} on spot if i|i'd love to hear {}|can we listen to {}|spin up {}|put the track {} on","play me the song {} on spot if i"):
            yield single(form.format(slot),"media.play_song",title=slot)
        for form in bank("find the pdf {}|find {} in my documents|search the local folders for {}|dig through my files for {}|hunt for {} in downloads|search for {} in finder|search local files named {}","locate {} inside my downloads folder"):
            yield single(form.format(slot),"files.search")
        for form in bank("the volume on {} was good|our battery lasted through {}|i was in a meeting about {} and the audio was terrible|i created a folder for {}|my friend downloaded {}|he told me his favourite song was {}|we are reading about {}|i heard the song {} on the radio|is the song {} famous|what is the difference between {} and this|i played {} this morning|we already started {} last week|somebody changed the brightness in {}|i read a book on display contrast called {}","my brother likes {}|he bought a battery for {}"):
            text=form.format(slot)
            yield single(text,"ai.query",text=text)
