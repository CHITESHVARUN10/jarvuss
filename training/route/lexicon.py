"""Token and phrase groups shared with the Rust tokenizer via the exported file."""

CUES = {
    "negative": "never|dont|do not|shouldnt|should not|must not|mustnt|not to|avoid|no need|not asking|wasnt asking|didnt ask|did not ask|dont want|refrain from|could you not|can you not|no thanks|forget it|never mind|nevermind|forget that|cancel that|disregard|leave it|not you|ignore that",
    "reported": "he|she|they|we usually|i usually|i already|myself|i might|i just|i was|ill|i will|i said|i told|i saw|i know|instructions say|last night|yesterday|i opened|i closed|we were|i heard|you said",
    "direction": "up|down|upwards|downwards|further|back to top|to the bottom",
    "compound": "then|after|before|and|when|once|unless|while|if it|if you think|if you see|instead|followed by|afterwards|based on",
    "reason": "should i|what|why|how|where|which|who|write|summarize|summarise|explain|decide|choose|think|compare|tell|describe|recommend|help|teach|read|review|draft|translate|make a list|reply|best|cheapest|research|on my screen|you see|remind|click|send|pay|buy|password|delete",
    "search": "find|looking for|look for|look up|lookup|where is the file|search|searching|serch|query|locate|hunt for|show results|look through|results for|scan|seek",
    "vague": "it|somewhere|something|that|this|whatever|anything|someplace|somewhere else",
    "spotlight": "spotlight|spot light",
    "files": "finder|files|file|folder|folders|pdf|downloads|documents|desktop|this mac|my mac|computer|local|drive|disk|spreadsheet|saved|hard disk",
    "web": "web|internet|online|google|goggle|youtube|you tube|browser|bing|duckduckgo|on safari|in safari|on chrome|in chrome|on brave|in brave",
    "here": "in this|on this|current page|current tab|this page|this tab|the page|inside|within|here|the word|this app|search bar|on spotify|in spotify|in mail|in messages|in slack|my chats|the app|this window|this document|this site|find text",
    "app": "safari|chrome|brave|mail|messages|music|terminal|spotify|finder|maps|app|notes|calendar|calculator|photos|preview|facetime|firefox|podcasts|slack|discord|zoom|settings|whatsapp|reminders|textedit|clock|contacts|xcode|telegram|excel|word|pages|numbers|obsidian|notion|vscode|code|arc|books|app store|activity monitor|keynote|camera|weather|teams",
    "window": "window|windows|fullscreen|full screen|half|tile|minimize|maximize|snap|monitor|display|split screen",
    "media": "playing|playback|song|track|shuffle|pause|resume|playlist|music|video|album|player|unpause|play|skip|paws",
    "audio": "loud|louder|volume|sound|audio|speakers|mute|unmute|quieter|quiet|silence",
    "screen": "brightness|dimmer|bright|dim|brighten|brighter|darker|contrast|resolution|darken",
    "tabs": "tab|tabs|new tap|close the tap",
    "scroll": "scroll|scrolling|scrawl|school|stroll|page up|page down|the top|the bottom|the page",
}
CUES = {name: terms.split("|") for name, terms in CUES.items()}
