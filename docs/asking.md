# Being let in without a password

Someone at the remote Mac can let a viewer in by accepting a popup, instead
of sharing the Mac's password. It is for helping a person who is at their
Mac. The password keeps working as before, and is still the only way in when
nobody is there.

## Turn it on

It is off until the owner of the remote Mac turns it on there: macrdp's menu,
**Let People Ask to Connect** (`--ask` on the command line). Both sides need a
macrdp that has it.

## Use it

1. In macrdp Viewer, pick the Mac, choose **Ask the person there** under Sign
   in, type the name they should see and connect. The viewer shows six digits
   and waits.
2. A popup comes up on the remote Mac, on top of everything, with your name,
   where the request comes from and six digits. Read each other the digits.
3. If they are the same, the person there picks what you may do (**Only
   Watch**, **Point Things Out** or **Control**; watching unless they change
   it, and never more than macrdp's menu allows) and clicks **Accept**.

While you are connected, a small panel on the remote Mac says so. There the
person can change what you may do, and **Stop** ends it at once, as does the
menu. Locking the Mac or switching to another user ends it too. The next time
you have to ask again. Turning the setting off takes back a popup that is
waiting.

## What a visitor gets

The whole screen, and with Control the mouse and keyboard, which is as much
as sitting at the Mac. What the person there would not see happening stays
behind the password: single apps in windows of their own, and the requests
macrdp-mcp makes (files, the clipboard, the accessibility tree, opening apps).

## When nobody can accept

| | |
| --- | --- |
| No answer | Declined after two minutes |
| The Mac is locked, or another user is on its screen | The viewer is told at once, and no popup is shown |
| Nobody is signed in | macrdp isn't running, so nothing answers |

## Other clients

Windows App and other RDP clients sign in with the password. RDP has no place
to show the digits. macrdp could draw them into the picture, but someone in
the middle could draw others over them, so the check would be worth nothing.
macrdp-mcp signs in with the password too.

## What protects it

**The connection.** Every connection is TLS with macrdp's own certificate,
which the viewer remembers the first time and checks after that. With a
password, that is what tells the viewer it has the right Mac, and the password
tells the Mac it has the right person. Without one, the six digits do both.

**The digits.** Both ends take a secret from their TLS 1.3 connection (its
exporter, RFC 9266) that nobody else has, and each adds a random number:

1. macrdp sends SHA-256 of `macrdp ask commitment` and its number: it can't
   change the number any more, and the viewer can't know it yet.
2. The viewer sends its own number.
3. macrdp shows its number, and the viewer checks it against step 1.
4. The digits are the first 8 bytes of HMAC-SHA-256, keyed with the secret,
   over `macrdp ask code`, the viewer's number and macrdp's, as a big-endian
   number modulo 1,000,000.

Someone in the middle has one TLS connection to each end, with two secrets,
so the two screens show different digits. Because of step 1 they can't try
numbers until the digits agree. They have one chance in a million for each
popup. The digits only help if the two people compare them: a name is only
what someone typed.

On a Mac the viewer hasn't connected to before, or whose certificate changed,
it also asks you whether the person there saw the same digits, before it shows
the screen and remembers the certificate. Otherwise someone in the middle could
simply say that the request was accepted.

**The popup.** Accept works only with the Mac's own mouse, trackpad and
keyboard. Clicks and keys that a program makes, which is how those of any
remote session arrive, are ignored, whatever connection they come from.
Accessibility features such as VoiceOver and Voice Control can press the
buttons as long as nobody is connected. Accept does nothing in the popup's
first second, so a click meant for something else doesn't count, and the
popup never takes the keyboard from the app in use.

**After it.** A visitor has no password, so macrdp doesn't trust it to behave
either: one that sends far more than macrdp Viewer does, or doesn't read what
it is sent, is cut off, so that Stop always works. Someone who was stopped
waits like someone who was declined.

**Repeated requests.** One popup at a time; others are told to try later.
When a viewer leaves, its popup says so for a few seconds, and nobody can ask
for 10 seconds after a request that wasn't accepted, so one popup can't slip
into the place of another. The same address waits 10 seconds, then 30, then 2
and 5 minutes. After five of them in ten minutes, whoever sent
them, macrdp takes no more until ten minutes have passed since the first. **Decline,
and No Requests for an Hour** stops them all, and the menu takes them again.
A request counts from the moment its digits exist, so leaving early to try
for better ones doesn't help.
