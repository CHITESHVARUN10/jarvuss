"""Synthetic route corpus. Development uses separate phrases and slot values."""
import itertools
import random

FRONTS = dict(finder="files", browser="web", music="here", chat="here",
              other="here", terminal="unclear", unknown="unclear")


def examples(development=False):
    rng = random.Random(4901 if development else 4900)
    rows = {}

    def choose(training, dev):
        return (dev if development else training).split("|")

    prefixes = choose("|please |um |hey jarvis |could you |can you just |okay so |would you please |i need you to |uh |hey |just |jarvis |actually |will you |i want you to |like |go ahead and ",
                      "hmm |alright |could we |if you would |hey could you |would you mind |")
    endings = choose("| please| right now| for me| thanks| now| if you can| okay", "| for a second| if possible")
    apps = choose("safari|chrome|spotify|mail|messages|music|slack|calendar|notes|terminal|finder|calculator|photos|maps|spot if i|goggle chrome",
                  "preview|podcasts|facetime|firefox")
    topics = choose("red kites|meal prep|garden schedule|the atlas|headphones|weather|jazz|tax receipts|travel|winter budget|pine trees|fonts|news|blueprints|the tide|dinner|next season|pdf guide|movies|guitar|reviews|lab notes|the invoice|lessons|groceries|solar power|dance class|desk chairs|a playlist|concert dates|green|screen repair|keyboards|volume control|that phrase|running shoes|proposal draft|first draft|original file|how to sew|photo filters|old projects|email draft|local news|window blinds|car keys|morning walk|plans|style guide|shipping|tax forms|user guide|desktop stand|startup|song titles|sport|camping list|luggage|maps|paper clips|pet care|golf clubs|hiking boots|keyboard tray|desk fan|chair|nuts|cooking|racing cars|flights|flowers|clip art|hotel|note|robot|spring break|instructions|stove|plant|line chart|insurance|teas|travel guide|ratings|newspaper|data|upload form",
                    "paint brushes|kiwis|policy draft|holiday|twilight|the offer|shipping label|rockets")

    def add(label, text, front=None, noisy=False):
        if noisy:
            text = rng.choice(prefixes) + text + rng.choice(endings)
        front = front or rng.choice(list(FRONTS))
        key = (text, front)
        assert rows.setdefault(key, label) == label, key

    def variants(label, train, dev, *slots):
        for pattern in choose(train, dev):
            values = list(itertools.product(*slots)) if slots else [()]
            rng.shuffle(values)
            for args in values[:24]:
                text = pattern.format(*args)
                add(label, text)
                for _ in range(1 if slots else (1 if development else 10)):
                    add(label, text, noisy=True)

    variants("tabs",
             "new tab|add another tab|open a fresh tab|make a blank tab|give me a new tab|close this tab|close the current tab|shut that tab|kill this tab|dismiss the tab|close tab|reopen the last tab|restore the tab i closed|undo closing the tab|bring back that tab|next tab|jump a tab ahead|go one tab over|previous tab|back one tab|switch to tab three|switch tabs|move to the first tab|take me to the next tab|another browser tab|one more tab|open a new tap|close the tap|tab to the left|show my tabs|how many tabs are open|hop to the last tab|move over one tab|make me a new tab in safari|close the active tab|new browser tab",
             "pop open a tab|take me back a tab|discard the front tab|switch to the fourth tab|undo the closed tab|another tab in chrome|one tab to the right|create a tab")
    variants("volume",
             "mute|unmute|mute the audio|silence the speakers|cut the sound|turn sound back on|mute my mac|crank up the volume|speak louder|bump up the volume|sound a bit lower|increase volume|lower the volume|bring the sound down|volume up|volume down|turn it up|turn it down|turn the volume up a notch|drop the sound a little|make it louder|make this quieter|make the speakers louder|less volume|more volume|bump the audio up|quieter please|a bit louder|sound off|sound on|full volume|what is the volume|how loud is my mac|un mute|turn the value me down|raise the sound|dial down the volume|shush the audio",
             "give me more sound|a tad quieter|quiet the speakers|boost volume|bring audio back|shut the sound off|louder than this")
    levels = choose("10|25|40|50|75|90|thirty|eighty|twenty five", "15|45|sixty")
    variants("volume", "set the volume to {}|sound at {} percent|volume {}|put the audio on {}|take volume down to {}|turn speakers up by {}|system volume {} percent",
             "adjust volume to {}|set sound level to {}", levels)
    variants("apps",
             "open {}|launch {}|start {}|open up {}|bring up {}|switch to {}|pull up {}|show me {}|focus {}|give me {}|fire up {}|take me to {}|can i get {} open|bring {} to the front|i need {} open|pop open {}|quit {}|exit {}|close {}|shut down {}|close out of {}|hide {}|get out of {}|open the {} app|go into {}|{} please|let me see {}|go to {}|boot up {}",
             "get {} going|put {} in front|switch over to {}|jump into {}|close down {}|could i see {}", apps)
    variants("scroll",
             "scroll {}|scroll {} a bit|scroll {} a notch|move the page {}|page {}|move {} the page|keep going {}|go further {} the page|slide {} the page|scroll this list {}|school {}|scrawl {}|stroll {}|keep scrolling {}|scroll {} slowly|a little further {}|go {} a page|pan {}|scroll {} in the sidebar|nudge the page {}|take this page {}|roll {}|scroll a little {}",
             "ease the page {}|scroll {} slightly|continue {} the list|move {} on this page|drift {} the page", ["up", "down"])
    variants("scroll",
             "scroll to the end|scroll to the top|to the bottom of the page|go to the very bottom|back to the top|scroll all the way down|stop scrolling|scroll more|scroll right|scroll left|keep scrolling|scroll a little further|show the bottom of this page|scroll to the very beginning",
             "get to the end of the page|return to the top|scroll toward the bottom|stop the scroll")
    variants("window",
             "snap the window to the {}|put this window on the {}|move it to the {} half|tile this {}|window {}|place the window on the {} side|dock this window {}|move the app to the {} side|make the window fill the {} half|shift the window {}|pin the window {}",
             "stick this window on the {}|align window {}|split the window to the {}", ["left", "right", "top", "bottom"])
    variants("window",
             "minimize this|shrink the window|maximize the window|fill the screen|make this window bigger|go fullscreen|leave full screen|center this window|middle of the screen for this window|new window|close the active window|move window to the next display|restore the window|switch windows|move this to the other monitor|hide the current window|make this full screen|put this window in the center",
             "minimise the app|make the window full size|bring the window back|put it on the next monitor|exit fullscreen")
    variants("display",
             "brighten the screen|dim it|lower brightness|raise the brightness|a little brighter|make my display darker|screen too bright|dim the monitor|make it brighter|turn brightness down|brightness up|brightness down|increase contrast|reduce contrast|change the resolution to 1080p|full brightness|make my screen less bright|boost the brightness|drop screen brightness|screen dimmer|what is my screen brightness|more contrast",
             "turn down my display brightness|a bit dimmer|brighten this|darken the display|make contrast higher")
    variants("display", "brightness {} percent|set brightness to {}|change contrast to {}|bring the screen brightness to {}",
             "adjust contrast to {}|screen brightness at {}", levels)
    variants("media",
             "play|pause|resume|next|skip|previous track|next track|skip this song|pause playback|play the previous song|stop the music|resume my music|continue playing|unpause|pause this video|pause the track|hit play|hit pause|put the music back on|rewind ten seconds|jump forward|skip ahead|skip back|restart the song|play my liked songs|shuffle my playlist|shuffle on|turn off shuffle|play music on spotify|play the video|go back a song|go to the next track|start the music|skip to the next song|another song|play that again|paws the music|stop playback|push play|pause it|change the song|put on some music",
             "pause whatever is playing|carry on playing|skip a track|back to the previous song|turn shuffle on|play another track|halt playback|resume this song")
    variants("media", "play {}|play the song {}|put on {} in spotify|shuffle the {} playlist|play {} on youtube",
             "start playing {}|play the album {}", topics)

    for front, place in FRONTS.items():
        for pattern in choose("search for {}|find {}|look up {}|search {}|look for {}|do a search for {}|run a search for {}|pull up results for {}|try searching for {}|serch for {}|do you mind searching for {}|help me find {}|lookup {}|query for {}|find more {}",
                              "query {}|search up {}|try to find {}|can i search for {}"):
            for topic in topics:
                add("search_" + place, pattern.format(topic), front, noisy=rng.random() < .65)

    for label, train, dev in [
        ("files", "find {} in finder|find my {} files|search finder for {}|locate the {} document|look for {} on my mac|search my files for {}|search for {} in my files|find the {} pdf|search downloads for {}|show files named {}|search on this mac for {}|look for a file called {}|find the {} folder|find {} in documents|search the hard drive for {}|find local files about {}|look on disk for {}|find the spreadsheet {}|look through my files for {}|search for {} on this computer|search in finder for {}|where is my file {}|show me where the {} file is|track down {} on this mac|find {} in my downloads|locate my {} file",
         "hunt for {} in finder|look up {} in my files|where is the file {}|search this mac for {}"),
        ("spotlight", "spotlight {}|search spotlight for {}|find {} with spotlight|look up {} in spotlight|use spotlight to search for {}|use spotlight for {}|do a spotlight search for {}|search for {} using spotlight|pull up spotlight and find {}|find {} via spotlight|type {} into spotlight|show spotlight results for {}|spot light search {}|search in spot light for {}|spotlight search for {}|bring up {} in spotlight|look for {} on spotlight|search {} with spot light",
         "run {} through spotlight|spotlight lookup {}|search for {} via spotlight|find {} using spot light"),
        ("web", "google {}|look up {} on google|search for {} online|search google for {}|search the web for {}|search youtube for {}|look up {} on the internet|find {} on the web|look online for {}|do a web search for {}|search {} on youtube|search for {} in chrome|find {} in safari|web search {}|search the internet for {}|look for {} on bing|find {} online|search {} in my browser|search duckduckgo for {}|google search {}|check the web for {}|goggle {}|use google to find {}|browse the web for {}",
         "run {} through google|use the browser to search {}|look for {} online|check the internet for {}"),
        ("here", "search here for {}|look for {} here|find {} on this page|search this app for {}|find {} in this document|look in this tab for {}|search the current page for {}|find the word {}|look up {} within this app|look for {} on the page|search in this window for {}|search spotify for {}|find {} in slack|search my chats for {}|search in mail for {}|look for {} in messages|find {} on this site|find {} in this app|search for {} in spotify|search for {} on this page|use the search bar here for {}|find {} in the current window|find text {}|look within this page for {}|find {} on the current tab|locate {} in the app|search this site for {}",
         "scan this page for {}|search within the app for {}|look for {} in this page|search {} right here")]:
        variants("search_" + label, train, dev, topics)

    variants("search_unclear",
             "search|do a search|search for it somewhere|find that|can you search|look it up somewhere|run a search|find it somehow|search for something|look for that thing|find what i mean|search for|look it up|search somewhere for that|find it|search this|try a search|look around for that",
             "look for something|search wherever|do a lookup|can we search|try searching")
    commands = choose("open photos|close that tab|turn it up|search for hats|play my music|move this window|scroll down|start safari|open a new tab|find slippers in finder|search spotlight for settings|mute|skip this|turn the brightness down|take a screenshot|quit mail|delete that|send the email|pay for it|click it|make a note|launch the browser|look that up|turn on shuffle|lock the screen|go to the next tab|type my password|look for roses|search for rice|query tickets|find a schedule|lookup pizza|pause it|skip|open calendar|display the file",
                      "start maps|exit full screen|raise the volume|switch tabs|open a document|pause the video|search for postcards|close the app|open finder")
    variants("ignore",
             "don't {}|dont {}|do not {}|don't ever {}|please never {}|never {}|no need to {}|there is no need to {}|no don't {}|you shouldn't {}|i didn't ask you to {}|i don't want you to {}|you must not {}|don't bother to {}|i said not to {}|don't go and {}|i did not say {}|i wasn't asking you to {}|you don't have to {}|don't actually {}|stop trying to {}|can you not {}|i was going to {}|she said {}|he told me to {}|i said i would {}|i could {} myself|the instructions say {}|when i {} it works|i usually {}|i'll {} later|they asked if i could {}|i'll {} myself|i know how to {}|did you say {}|{} no wait never mind|{} no don't|{} actually don't|{} just kidding|forget it don't {}",
             "please do not ever {}|i never asked to {}|you really shouldn't {}|don't you {}|she wanted to {}|i might {} later|i can {} myself|we usually {}|{} actually never mind", commands)
    variants("ignore",
             "never mind|nevermind|forget it|not you|ignore that|that was not for you|i was talking to someone else|cancel that|leave it alone|don't do that|thanks|all right|no thanks|i'm on the phone|i just opened the app|i already did it|the weather is great|i'll be there soon|let's get lunch|that song was nice|i love that|we should leave|yeah i saw that|hi how are things|i was talking about music|those tabs were open|that window was closed|the volume is fine|it's already playing|i'm looking for my shoes|i found it|nothing at all|good night|wrong person|that was a joke|we met last week|the food is ready|can you hear me on the call|i closed the browser|i'm not asking you",
             "i was chatting with a friend|carry on without me|it's already open|we're having tea|leave things as they are|my mistake|please disregard that|forget what i said|thank you so much")
    variants("assistant",
             "how do i {}|why can't i {}|how can i {}|explain how to {}|what happens if i {}|is it safe to {}|should i {}|why did you {}|is there a way to {}|remind me to {}|write a script to {}|write an email about how to {}|tell me when to {}|what does it mean to {}|teach me to {}|who can {}|when should i {}|help me decide whether to {}|please explain how to {}|show me how i could {}|can you tell me how to {}|help me understand how to {}|{} and return to the previous page|{} then summarize it|{} and find the best choice|{} and explain what happened|{} and then close the app|{} and take notes|{} then tell me what you see|{} if it looks right|{} after checking the page|{} when you're done|{} unless the window is busy|don't {} instead show me the options|check if i can {}|read the screen and {}|first {} then open chrome",
             "tell me how i could {}|what if i {}|can you explain why i can't {}|{} and write a summary|{} then go back|{} if you think it makes sense|could you show me how to {}|before you {} check with me", commands)
    variants("assistant",
             "why is {} so popular|what is {}|what do you know about {}|help me with {}|compare {} with this|write about {}|tell me about {}|how much is {}|summarize {}|give me ideas for {}|draft a note on {}|translate {}|what does {} mean|review {}|make a list of {}|find the best {} and explain why|search for {} and summarize the results|read the {} on this page|research {}|delete {}|send {} to the team|buy {}|pay for {}|enter my password for {}|click on {}|look at {} and tell me what's wrong|what do you see about {}|copy {} into the chat|check the status of {}|which {} should i get|do you think {} is worth it",
             "write a paragraph on {}|explain {} to me|where can i get {}|why would anyone want {}|help me choose {}|look at the results for {} and compare|describe {}|find {} and email it|can i afford {}", topics)
    variants("assistant",
             "what's on my screen|is this correct|read this page|click the red icon|choose one|tell me what you see|what is the best option|help me|explain this error|reply to this|read the first tab|which window should i close|fix my audio|why is the sound off|which song is this|what time is it|write a response|scroll until you see a sale|how many buttons are there|where am i|delete my files|send it|pay now|open the cheapest result|tell me a joke|what is wrong with my browser|can you see that|summarize the page|do that again|are you there|tell me more|continue|figure it out|remind me tomorrow|sign in|fill out the form|what are my options|make this sound better",
             "is there a cheaper option|read the warning|what should i press|choose the biggest file|why is this happening|reply for me|is the page open|tell me a story")
    # Negative prompt examples use the same vocabulary as positive dictation.
    variants("prompt",
             "prompt mode|start prompt mode|switch to prompt mode|enter prompt mode|take down a prompt|record a prompt|dictate a prompt|start a prompt|i want to dictate a prompt|let me dictate my prompt|listen for a prompt|i have a prompt|capture a prompt|write down my prompt|note down this prompt|i will dictate a prompt|make a new prompt|take a prompt for the editor|start recording my prompt|ready for a prompt|let's do a prompt|prompt recording|begin prompt dictation|prompt please",
             "begin a prompt|let me speak a prompt|start taking my prompt|go into prompt mode|enable prompt recording")
    variants("prompt",
             "write a prompt for the assistant saying {}|write a prompt about {}|create a prompt for {}|take down a prompt saying {}|prompt mode {}|dictate a prompt {}|prompt for my editor: {}|my prompt should read {}|take this prompt {}|i want my prompt to say {}|dictate the following prompt {}|here's my prompt: {}|record the following prompt {}|make a prompt to {}|send a prompt to the agent saying {}|i need a prompt that says {}|new prompt {}|the prompt is {}|type this prompt for me {}|put this into a prompt {}|compose a prompt for the bot to {}|draft a prompt telling it to {}|here is a prompt {}|write this prompt: {}",
             "build me a prompt for {}|use this as the prompt {}|prompt mode: {}|make my prompt read {}|take this prompt down {}", commands + topics)
    variants("assistant",
             "open the command prompt|clear the prompt|what is a prompt|why is there a password prompt|dismiss that prompt|what does this prompt mean|explain the system prompt|which prompt should i use|fix the command prompt|tell me about prompt engineering|help me evaluate my prompt|is my prompt correct|close the terminal prompt|read that prompt|improve this prompt|edit the current prompt|copy the prompt|click on the prompt|the prompt is broken|explain what prompt mode does|how do i dictate a prompt|ignore the prompt and continue",
             "reset this prompt|what is prompt injection|translate that prompt|close the command prompt|explain the login prompt")
    variants("assistant",
             "compare {} across websites|find {} and compare prices|show me which {} i should buy|look for the lowest price on {} across stores|compare prices for {}|check these tabs for {}|can you recommend {} based on reviews|which of these {} is cheapest|choose the best {} on this page|check multiple sites for {}|find and rank {}|read the reviews and shortlist {}|find me {} and pick the best one|tell me the differences between {} and this|i am writing a note about {}. the battery volume and display should be mentioned in our report.|write this down. {}. adjust the brightness. there is a problem with the screen.|this is a long description of {}. i need you to include the current volume in a summary.",
             "weigh the pros and cons of {}|find me {} and compare the offers|pick a cheap {} from all the tabs|these are notes on {}. our speakers and volume sounded wrong. the battery had died.", topics)
    products = choose("mixer|plane ticket|train|hotel|laptop|smartphone|apartment|cafe|flight|bus|bicycle|charger|headset|gaming monitor|dinner place|recipe|discount|shoe shop|electric car|bike|taxi|weekend trip",
                      "suitcase|tram|headphones|keyboard|room|printer")
    variants("search_web",
             "find me a {}|find me some {}|find me {} on sale|look up reviews for the new {}|find me the best {}|look up reviews of {}|find me a {} under 50,000|look for a {} near me|find me a {} to pune|search for {} tickets|find a {} online|find me {} prices|find me a cheap {}|find me a {} in town|show me {} deals|find me {} below 400|look up {} ratings|find me {} for sale|find reviews for {}|where can i buy a {} online",
             "look up reviews for {}|find me some {} options|search for {} under 250|find me a {} tomorrow", products)
    variants("search_web",
             "find me {} on youtube|find {} videos on you tube|search amazon for {}|look up {} on github|search wikipedia for {}|look for {} on reddit|find me {} on duckduckgo|search git hub for {}|find me {} on amazon|look up {} on wikipedia|check bing for {}|find videos of {} on youtube|youtube {}|show me {} on youtube",
             "look for {} in wikipedia|find me {} via youtube|find {} on github|search reddit for {}", topics)
    variants("search_files", "find my {} pdf|find my {}|find me my {} document|show me my {} files|open my {} folder|find the {} file on my drive|locate my {}|look for my {} spreadsheet|search my downloads for {}|look in finder for {}",
             "find my {} doc|find my {} report|locate the {} pdf", topics)
    variants("display",
             "turn up my display|turn down the backlight|raise the screen brightness|make the display dimmer|make my monitor brighter|darken my screen|dial back the brightness|raise the backlight|increase display brightness|bump up the brightness a little|bring the brightness down|reduce the screen glare|bright ness up|bright nest down|dim my display|turn the contrast up|decrease the contrast|lower the illumination|make the display less bright|how bright is the display",
             "raise the monitor brightness|make this display darker|brighten my monitor|dim my backlight|push up the contrast")
    variants("scroll", "slow a little {}|slow {} a bit|skroll {}|scrol {}|scroll a bit {}|squirrel {} a bit|s croll {}|scrowl {}|school a little {}|move this page {}|scroll {} just a little|go a little {} the page",
             "slow a bit {}|skrol a little {}|scrawl this page {}", ["up","down"])
    variants("assistant",
             "compare the prices of {} in both tabs|find me a {} and compare it to the one in my cart|look for a {} across shops and pick the cheapest|check prices for a {} on a few sites|which {} is better|search for the most affordable {} on different websites and report back|give me the best price for a {} from several stores|recommend the best {} after checking the reviews|read these {} reviews and summarize|is this {} any good|how much is this {} in dollars",
             "rank the {} choices by cost|compare the {} offers from each store", products)
    variants("prompt",
             "start a prompt for {} saying turn the music up|capture the prompt for {}|make a prompt for {} that says search for a hotel|i'd like to dictate a prompt to {}|send this as a prompt for {}: tell me a story|write a new prompt to {} asking it to open the settings|prompt {} to make a slide deck|i'm going to dictate a prompt for {}|take a prompt for {}|record my next prompt to {}|compose a prompt for {} saying increase brightness",
             "please prepare this prompt for {}: find a train|i need to speak a prompt for {}", ["the assistant","the developer","the editor","the bot","my agent","the model","chatgpt","codex","claude"])
    variants("assistant",
             "where is the command prompt|explain that terminal prompt|is this prompt safe|help me with the prompt|i don't understand the new prompt|what does the prompt say|why am i seeing a prompt|show me my previous prompts|which prompt did i use|can you open command prompt|reset the command prompt|look for a prompt in my history|where can i find my prompt|switch off prompt mode|are you recording a prompt|the prompt won't load|does this app show a login prompt|stop prompt mode|what makes a good prompt|what is prompt mode",
             "should i trust this prompt|what is that permission prompt asking for")
    variants("ignore",
             "he already opened {}|i need to check {} later|we discussed {} yesterday|my friend usually opens {}|she was on {} all day|let me open {} myself|i can see {} is running|i've finished using {}|i used {} yesterday|{} is open already|he closed {}|i wish {} were faster|i heard you using {} on the call|i left {} running|i'm talking to a friend about {}",
             "we have {} open|i was reading about {} earlier", apps)
    variants("ignore","hold off on that|not now|never mind that|wait don't do it|no stop|leave the brightness alone|skip opening the browser|hold off on changing volume|don't touch anything|keep the volume unchanged|we're still on a call|that wasn't meant for you|forget that request|just talking to my friend|that's all thanks|the battery looks fine",
             "please don't do that|i was speaking to the other person")
    variants("display", "turn the screen up|turn the screen down|lower my display light|more backlight|brightness a notch higher|turn my monitor light down|brighten this display|brighten the monitor|raise my display a bit|take the brightness down a notch|make that screen lighter|brighten it up|dim it down|reduce screen brightness|boost the screen light|my screen is too dim|less brightness|brighten my laptop|bring up the contrast|turn down screen contrast|increase bright ness|raise the bright nest|bring the brightness up|a little more light on my display",
             "bring the screen brightness up slightly|lift my screen brightness")
    variants("scroll", "scroll the page {}|scroll just a little {}|slow {} a little|continue scrolling {}|scroll this {}|can you go a little further {}|scroll a little bit {}|scroll slightly {}|roll a little {}|scroll {} a touch|screw all {}|skull a little {}|continue {} the page|slowly scroll {}|scroll {} on this page|scroll {} very slowly",
             "scroll {} just a touch|skroll it {}", ["up","down"])
    return [dict(text=text, front_kind=front, label=label) for (text, front), label in rows.items()]
