# macrdp Viewer by UDP

macrdp Viewer's connection is TLS over TCP. On TCP a lost packet holds up
everything behind it until it has been sent again, whatever it belonged to: the
next picture, a key press, another window. So once signed in, macrdp and the
viewer also talk by UDP, on the same port number, and send most messages that
way. The messages are the same ([viewer-protocol.md](viewer-protocol.md)); this
is about how they travel. The TLS connection stays: it signs in, hands out the
keys, carries large copies, and takes over by itself wherever UDP does not get
through.

The code is in `transport/` (plain C, no Apple frameworks), used by both sides:
`dgram.c` is the protocol without sockets or clocks, `dglink.c` adds those,
`fec.c` is the parity. `server/viewerlink.m` and `viewer/Core/Link.swift` say
what goes on which stream.

## Starting

The viewer's hello has flag 16. After the welcome, macrdp offers UDP over TLS:

| Type | Name | Fields |
| --- | --- | --- |
| 71 | offer (macrdp to viewer) | u16 UDP port, u32 connection, 32 bytes: macrdp's key, 32 bytes: the viewer's key |
| 14 | linked (viewer to macrdp) | (none): the first numbered message |
| 72, 15 | numbered (macrdp to viewer, viewer to macrdp) | u32 stream, u32 number, u32 barrier, then a message (its type and fields): one that goes by TCP in place of UDP |

From then on both sides number their messages. They go by TCP until UDP is
known to work, which takes a round trip or two:

1. The viewer sends hello datagrams of 1200 and 1440 bytes.
2. macrdp answers each with one of the same size, holding a random challenge.
3. The viewer sends the challenge back. Now macrdp knows that the viewer
   receives at that address, and which size gets through both ways.

## Streams

Each message has a stream and a number in it. A stream's messages arrive
complete and in order, and streams do not wait for each other. Each window's
pictures are a stream of their own; so are the screen's, the pointer, the sound
and the clipboard; everything else is stream 0, the control messages. The
viewer has two: its acknowledgements and pings, and everything else, so that
keys, clicks and what they are for stay in order.

A message of another stream carries the number of control messages before it
(its barrier) and is not delivered until they have been: a picture never comes
before the message that opened its window. The other way round, a picture that
was sent before its window closed and comes after is dropped by the viewer.

Because the number goes with the message and not with the way it travels, UDP
and TCP can be mixed freely. When nothing has been acknowledged for half a
second, all that is outstanding is sent again by TCP, and what comes twice is
dropped. Nothing has to be resynchronised, and no keyframe is needed. UDP is
tried on, and takes over again when it answers.

## Datagrams

| Bytes | |
| --- | --- |
| 1 | 0xd6 |
| 4 | connection |
| 8 | datagram number, from 0 |
| ... | frames, sealed with AES-256-GCM. The nonce is 4 zero bytes and the datagram number; the 13 bytes above are authenticated too |
| 16 | tag |

| Frame | | Fields |
| --- | --- | --- |
| 0 | padding | the rest of the datagram |
| 1 | acknowledgement | u64 highest number received, u32 when (µs, the receiver's clock), u32 µs since, u8 ranges, then each: u16 gap below the one before, u16 length less one |
| 2 | piece | u32 stream, u32 number, u32 barrier, u32 message size, u16 piece size, u16 piece, u16 bytes, the bytes |
| 3 | ping | (none): asks for an acknowledgement |
| 4 | hello | u64 token, u64 0 |
| 5 | reply | u64 token, u64 challenge |
| 6 | confirm | u64 challenge, u64 datagram size |

## Loss

A message is cut into pieces of a datagram each, in blocks of up to 160. Each
block gets Reed-Solomon parity: any as many pieces as it has data give it back.
There is always one piece of parity, and as many more as the loss of the last
while calls for. A message of one piece (a key, an acknowledgement) goes twice,
3 ms apart.

Every datagram is acknowledged, within a millisecond at most. The sender knows
which pieces each held, so when datagrams are lost it can tell whether what has
arrived and what is under way still makes the block whole. Only if not does it
send more. A datagram is lost once three later ones have arrived, or a quarter
of a round trip after a later one has; with nothing later, after a round trip
and its usual variation. When that has happened twice without an answer, two
datagrams at a time try every 25 ms, so the picture moves again as soon as the
radio is back.

Pictures that depend on a lost one are not thrown away and no keyframe is asked
for. At most two pictures are on their way at once, so sending the missing
pieces costs less, and takes less time, than encoding something new.

## Speed

Datagrams are spaced out rather than sent at once, so that a large picture does
not overflow the queue of an access point. The sender starts at 100 Mbit/s and
adjusts at every few milliseconds of a burst:

- faster while the delay does not grow, up to 1.25 times what was seen to arrive;
- down to what arrives when datagrams wait more than 5 ms in the network's queues;
- on loss without delay, slower once: if the loss stays, it is the radio's and
  counts as usual from then on, if it goes, a queue was too short.

With too little to send to judge by, it creeps back up to 100 Mbit/s.

At most that rate times the shortest round trip plus 12 ms is on its way. Bit
rate follows: macrdp has the encoder make pictures for 70% of what the network
carries, when that is less than it would use anyway.

## Safety

- Keys are random, new for each connection, one for each direction, and only
  ever travel inside TLS, after sign-in.
- A datagram that does not authenticate is dropped without an answer. So is one
  that was seen before.
- To an address that has not echoed the challenge, macrdp sends nothing but the
  challenge, never more bytes than came. It can't be used to flood others.

## Why this way

- **Not QUIC.** Its datagrams are the right shape, but OpenSSL's QUIC has none,
  and Apple's needs the certificate in a keychain on macrdp's side and leaves
  congestion control for datagrams to itself. With our own, parity and
  resending can know what a picture is, and all of it can be tested without a
  Mac.
- **Sending again rather than long-term reference frames.** Apple's High
  Performance screen sharing recovers with these: the encoder makes the next
  picture from the last one that is known to have arrived. That saves a wait
  when the round trip is long or many pictures are on their way. Here two are,
  and a round trip in the house is a few milliseconds, less than encoding a
  picture.
- **One picture, not strips.** Apple cuts the screen into four, each a video of
  its own, which lets four encoders and decoders work at once and limits what a
  loss costs. Parity does the second here; the first matters for much larger
  screens than have been tried.

## Testing

`tools/transport/simtest.c` runs both sides on a made-up clock and network:
contents and order under loss, reordering, duplicates and damage, falling back
and coming back, strangers. `badnet.c` is a tunnel interface that makes a computer's
own traffic lossy (`nets.h` has the networks), for TCP as for UDP;
`linkbench.c` sends made-up pictures through it, and `viewer.sh` macrdp Viewer's
benchmark. All but the last run on Linux too, and do on every push.

## Measured

`linkbench` on one of GitHub's Macs (an Intel virtual one, macOS 15, run
51680892506): made-up pictures, 60 a second and 40 Mbit/s, TCP and UDP right
after each other. Milliseconds from handing a picture over to having all of it.
That Mac's own hiccups are in all of these: without them, the first line would
be near the network's millisecond.

| Network | | Pictures/s | Half within | 95% within | 99% within | Longest standstill |
| --- | --- | --- | --- | --- | --- | --- |
| 1 Gbit/s, no loss | TCP | 54 | 10 | 30 | 49 | 98 |
| | UDP | 53 | 8 | 32 | 51 | 107 |
| 300 Mbit/s, 0.1% lost | TCP | 52 | 13 | 48 | 72 | 114 |
| | UDP | 51 | 9 | 27 | 41 | 86 |
| 1% lost | TCP | 36 | 34 | 118 | 255 | 305 |
| | UDP | 52 | 8 | 21 | 41 | 82 |
| 3% lost | TCP | 12 | 117 | 437 | 749 | 702 |
| | UDP | 53 | 9 | 28 | 48 | 159 |
| half lost for 10 ms, every 0.4 s | TCP | 49 | 12 | 50 | 105 | 261 |
| | UDP | 55 | 9 | 29 | 49 | 91 |
| nothing for 100 ms, every 1.6 s | TCP | 43 | 9 | 37 | 285 | 543 |
| | UDP | 52 | 8 | 31 | 123 | 191 |
| delay varying by up to 10 ms | TCP | 36 | 30 | 110 | 203 | 197 |
| | UDP | 51 | 13 | 33 | 50 | 91 |
| 30 Mbit/s: less than the pictures need | TCP | 30 | 50 | 124 | 197 | 146 |
| | UDP | 25 | 68 | 165 | 227 | 175 |
| 100 Mbit/s with a very short queue | TCP | 42 | 13 | 38 | 59 | 206 |
| | UDP | 33 | 17 | 50 | 97 | 300 |

In the last two TCP is the better one: it fills a link that is too slow more
closely. macrdp itself makes smaller pictures then, which `linkbench` does not.

The viewer itself (`viewer.sh`, macOS 15 on Apple silicon, one run): a page
that scrolls, HEVC 4:4:4, 1024x768, about 4 Mbit/s and 13 to 26 pictures a
second, which is what these virtual Macs manage. Milliseconds from macrdp's
capture to the decoded picture. Twelve seconds each, without loss four times
and with 0.1% lost twice, averaged.

| Network | Half within: TCP | UDP | 95% within: TCP | UDP | Longest time without a new picture: TCP | UDP |
| --- | --- | --- | --- | --- | --- | --- |
| no loss | 17 | 17 | 31 | 33 | 119 | 111 |
| 0.1% lost | 21 | 23 | 42 | 38 | 118 | 113 |
| 1% lost | 29 | 23 | 78 | 37 | 297 | 139 |
| 3% lost | 71 | 23 | 365 | 31 | 941 | 138 |
| half lost for 10 ms, every 0.4 s | 27 | 24 | 80 | 46 | 151 | 114 |
| nothing for 100 ms, every 1.6 s | 27 | 26 | 340 | 136 | 552 | 261 |
| delay varying by up to 10 ms | 37 | 33 | 141 | 64 | 191 | 156 |

An earlier run says the same: with 3% lost, 95% within 277 ms by TCP and 28 by
UDP. With UDP blocked the viewer signs in and shows the picture by TCP, with
nothing to do. None of this was measured between two real Macs, on an iPhone or
on real Wi-Fi.
