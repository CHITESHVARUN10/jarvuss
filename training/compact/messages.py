"""Voice messages in a chat, and requests that only sound like one."""
from itertools import product


def voice_messages(dev, single):
    def bank(train, validation):
        return (validation if dev else train).split("|")

    names = bank("Asha|Ravi|Tom|my brother|Dr Mehta|Lena Park|mum|the plumber", "Noor|my sister|Uncle Joe")
    nouns = bank("voice message|voice note|audio message|voice clip|voice recording|audio note|whatsapp voice message|voice messages|voice not", "audio clip|whatsapp audio|voice memo")
    plain = bank("play the {}|play that {}|play this {}|play {}|listen to the {}|play the last {}|play the latest {}|put on the {}|start the {}|let me hear the {}|i want to hear the {}|play back the {}|run that {}|can i listen to the {}|go ahead and play the {}|hit play on the {}|press play on the {}|play the {} in this chat|play the {} he sent|play the {} she just sent me|play the {} they sent|play the {} that was sent|play the {} that came in|play the new {}|play the {} on whatsapp|play their {}|open and play the {}|replay the {}|play the {} again|play the second last {}|play the first {}",
                 "could we hear the {}|play me that {}|play the most recent {}|start playing that {}|play the {} that i got|let's hear the {} they left")
    named = bank("play the {n} from {p}|play {p}'s {n}|play the {n} {p} sent|play the {n} that {p} sent me|listen to {p}'s {n}|let me hear the {n} from {p}|play the last {n} from {p}|play the {n} sent by {p}|play what {p} said in the {n}|put on the {n} from {p}",
                 "could i hear the {n} from {p}|start {p}'s {n}|play the {n} i got from {p}")
    for noun in nouns:
        for pattern in plain:
            yield single(pattern.format(noun), "chat.play_message")
        for pattern, person in product(named, names):
            yield single(pattern.format(n=noun, p=person), "chat.play_message")
    for text in bank("play the message|play that message|play this message|play the last message|play the message he sent|play the message she sent|play the message that was sent by that person|play the message sent by that particular person|play the message from Asha|play Ravi's message|play the message from Tom|play the message they sent me|play the audio he sent|play the audio she sent me|play the audio from Lena|play the audio in this chat|play the recording he sent|play the recording from Ravi|play what she sent|play his message|play her message|play their last message|listen to the message|listen to his message|play the message in whatsapp|play the message on whatsapp|play the audio in whatsapp|play the unread message|play the new message",
                      "play the message that person sent|listen to the message from Noor|play Noor's message|play the audio that he sent me|play the message in this chat|play her last message"):
        for prefix in ["could you "] if dev else ["", "please ", "can you ", "jarvis ", "okay now ", "um "]:
            yield single(prefix + text, "chat.play_message")

    # Songs keep the word "message", and sending or reading a message is not playing one.
    for title in bank("Message in a Bottle|The Message by Grandmaster Flash|Message to My Girl|Message Personnel|Voices|Voice of Autumn|Sound of Silence|Message of Love|Audio|Radio Message|Dear John|Letter to You",
                      "Message from Yuz|The Last Message|Voice in the Rain"):
        for pattern in bank("play {}|play the song {}|play {} on Spotify|put on {}|can you play {}|i want to hear {}|start playing {}|play {} please", "play the track {}|could i hear {}"):
            yield single(pattern.format(title), "media.play_song", title=title)
    for noun, pattern in product(nouns, bank("send a {}|record a {}|send Asha a {}|reply with a {}|make a {}|delete the {}|forward the {} to Ravi|what does the {} say|transcribe the {}|who sent the {}|don't play the {}|i already played the {}|she sent me a {} yesterday|how do i send a {}|save that {}|the {} was too long|was there a {}",
                                               "write down the {}|never play the {}|share the {}|did you get my {}")):
        text = pattern.format(noun)
        yield single(text, "ai.query", text=text)
    for text in bank("read the message|open the message|reply to the message|send a message to Ravi|write a message|delete the message|copy the message|what does the message say|read me his message|forward the message|who is this message from|send the message|don't play the message|translate the message|type a message|read the last message from Asha",
                     "read out her message|answer the message|edit the message"):
        for prefix in ["please "] if dev else ["", "can you ", "please "]:
            yield single(prefix + text, "ai.query", text=prefix + text)
