package main

import (
	"math/rand/v2"
	"strings"
)

// Post is a link a friend shares as a card. The links are the proofs'
// working sets (BrowserCore/Proofs/ProofCorpus.swift, research/messages-proofs.md):
// public posts that load, never the deleted, private or age-gated ones. The
// card is read at send time (card.go); the values here fill what the read
// does not give. Vetted 2026-12-05: every Instagram and YouTube post below
// brings its picture; X's oEmbed has none, as in the app. TikTok is left
// out: logged out, its page and its oEmbed give neither a caption nor a
// picture, so its card would read "TikTok - Make Your Day".
type Post struct {
	URL, Author, Handle, Title, Say string
	Video                           bool
	Seconds                         int // the video's length, pinned when known (YouTube's lengthSeconds)
}

var posts = []Post{
	{URL: "https://www.instagram.com/p/DYhqaremniv/", Author: "NASA", Handle: "nasa", Title: "The Milky Way from space", Say: "look at this 🌌"},
	{URL: "https://www.instagram.com/p/CUyGAcRJBLx/", Author: "NASA", Handle: "nasa", Title: "It takes two to tango", Say: "hubble never misses"},
	{URL: "https://www.instagram.com/p/BJBGjUSDf2T/", Author: "National Geographic", Handle: "natgeo", Title: "Photo by Randy Olson", Say: "this photo though"},
	{URL: "https://www.instagram.com/p/B4A3Fsup8q0/", Author: "NASA", Handle: "nasa", Title: "That's here. That's home.", Say: "made me feel tiny"},
	{URL: "https://www.instagram.com/reel/DDmBy_zRria/", Author: "SunshineNate", Handle: "sunshinenateastro", Title: "Jupiter and the Moon", Say: "jupiter!! with a phone telescope", Video: true},
	{URL: "https://www.instagram.com/reel/C_qU9qyo9_M/", Author: "Emilio Piano", Handle: "emilio.piano", Title: "Piano", Say: "how is he this good", Video: true},
	{URL: "https://www.youtube.com/watch?v=9bZkp7q19f0", Author: "officialpsy", Handle: "officialpsy", Title: "PSY - GANGNAM STYLE M/V", Say: "throwback 😂", Video: true, Seconds: 252},
	{URL: "https://www.youtube.com/watch?v=kJQP7kiw5Fk", Author: "Luis Fonsi", Handle: "LuisFonsiVEVO", Title: "Despacito ft. Daddy Yankee", Say: "this was on all night", Video: true, Seconds: 282},
	{URL: "https://youtu.be/dQw4w9WgXcQ", Author: "Rick Astley", Handle: "RickAstleyYT", Title: "Never Gonna Give You Up", Say: "trust me, watch this", Video: true, Seconds: 213},
	{URL: "https://www.youtube.com/shorts/YlvcFJOE-OE", Author: "MrBeast", Handle: "MrBeast", Title: "Giving iPhones Instead Of Candy", Say: "lol imagine", Video: true, Seconds: 40},
	{URL: "https://x.com/NASA/status/1383221042504638464", Author: "NASA", Handle: "NASA", Title: "Mars Helicopter spin test", Say: "a helicopter. on mars."},
	{URL: "https://x.com/NASAWebb/status/1489319970324496386", Author: "NASA Webb Telescope", Handle: "NASAWebb", Title: "First photons", Say: "webb's first light ✨"},
}

// Persona is how one friend writes.
type Persona struct {
	Greet, Ask, Link, Plain, Group []string
	Emoji                          []string
	Display                        string // the profile name; "" is the title-cased friend name
}

var personas = map[string]Persona{
	"ana": {
		Greet: []string{"heyy!", "hiii 👋", "hey you!", "omg hi"},
		Ask:   []string{"yes!! 100%", "hmm let me think", "not sure tbh, you?", "honestly yes", "depends 👀"},
		Link:  []string{"omg watching now", "this is so good 😂", "how did you find this", "saving this"},
		Plain: []string{"haha same", "wait really?", "love that", "tell me more", "that's so you", "ok but why is that so funny", "noted ✍️"},
		Group: []string{"made us a group for saturday 🎉 who's in?"},
		Emoji: []string{"❤️", "😂", "🔥", "👍"},
	},
	"robin": {
		Greet: []string{"yo", "hey!", "what's up"},
		Ask:   []string{"I think so?", "probably", "no idea lol", "yeah why not"},
		Link:  []string{"lmao", "classic", "ok this is great", "sending this to everyone"},
		Plain: []string{"fair", "ha", "true", "same here", "sounds good", "nice"},
		Group: []string{"in! 🙌"},
		Emoji: []string{"😂", "👍", "🙌"},
	},
	// Plain Team, review mode's one friend (review.go): short, polite, true.
	"team": {
		Display: "Plain Team",
		Greet:   []string{"Hi! Thanks for trying Plain.", "Hello! Good to meet you here.", "Hi there 👋"},
		Ask:     []string{"Good question! Only your phone and ours can read this chat, not Plain's server.", "Happy to help. Try sending a link: it arrives as a card.", "Yes! And you can react to any message: touch and hold it."},
		Link:    []string{"Thanks for the link!", "Got it, thanks for sharing."},
		Plain:   []string{"Got it, thanks!", "Message received 👍", "Thanks! Touch and hold a message to react or reply.", "Nice. Everything here is end-to-end encrypted."},
		Group:   []string{"Hi everyone!"},
		Emoji:   []string{"👍", "❤️"},
	},
	"kai": {
		Greet: []string{"hello hello", "hey 🙂", "oh hey"},
		Ask:   []string{"good question", "yes", "maybe later?", "let's see"},
		Link:  []string{"wow", "beautiful", "ok I'm hooked", "thanks for this"},
		Plain: []string{"mm", "agreed", "love it", "go on", "ha, nice", "makes sense"},
		Group: []string{"count me in"},
		Emoji: []string{"✨", "❤️", "👏"},
	},
}

func persona(name string) Persona {
	if p, ok := personas[name]; ok {
		return p
	}
	return personas["robin"]
}

func pick(list []string) string { return list[rand.IntN(len(list))] }

// replyTo chooses a short, natural reply to what someone wrote.
func replyTo(name string, in string, link bool) string {
	p := persona(name)
	t := strings.ToLower(strings.TrimSpace(in))
	switch {
	case link:
		return pick(p.Link)
	case hasWord(t, "hi", "hey", "hello", "hola", "yo", "hii", "heyy", "sup"):
		return pick(p.Greet)
	case strings.HasSuffix(t, "?"):
		return pick(p.Ask)
	}
	return pick(p.Plain)
}

func hasWord(t string, words ...string) bool {
	for _, w := range strings.FieldsFunc(t, func(r rune) bool { return !(r >= 'a' && r <= 'z') }) {
		for _, x := range words {
			if w == x {
				return true
			}
		}
	}
	return false
}

// typo is a misspelled form of a reply (one letter doubled), fixed later
// by an edit.
func typo(s string) string {
	var idx []int
	for i := 1; i < len(s); i++ {
		if s[i] >= 'a' && s[i] <= 'z' {
			idx = append(idx, i)
		}
	}
	if len(idx) == 0 {
		return s + "!"
	}
	i := idx[rand.IntN(len(idx))]
	return s[:i] + s[i:i+1] + s[i:]
}

func title(name string) string {
	if name == "" {
		return name
	}
	return strings.ToUpper(name[:1]) + name[1:]
}
