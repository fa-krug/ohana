---
title: Privacy policy
description: Privacy policy for ohana.fa-krug.de and the Ohana app
---

# Privacy policy

This policy explains which personal data is processed when you visit **ohana.fa-krug.de** and
when you use the **Ohana app** for iPhone, iPad and Mac. In short: this website doesn't track
you, and the app sends your data, your family's documents included, only to the Ohana server you
connect it to. If you turn on notifications in the app, they pass through our push relay encrypted,
so we can't read them. The relay also tells your devices *that* files of your family changed, never
which files or whose.

*Last updated: 25 December 2026*

## Who is responsible

The controller within the meaning of the General Data Protection Regulation (GDPR) for this
website and the Ohana app is:

<Operator />

## This website

### Hosting on GitHub Pages

This website is a static site hosted by **GitHub Pages**, a service of GitHub, Inc., 88 Colin P
Kelly Jr Street, San Francisco, CA 94107, USA. When you open a page, your browser sends GitHub
technical data that every web server receives: your IP address, the date and time, the page
requested, the referring page, and your browser and operating system. GitHub processes this
data to deliver the website and to keep the service secure, and may keep it in log files for a
limited time. The legal basis is Art. 6(1)(f) GDPR: the legitimate interest in presenting this
website reliably and securely.

GitHub may process this data in the USA. GitHub, Inc. is certified under the EU-U.S. Data
Privacy Framework, on the basis of the European Commission's adequacy decision (Art. 45 GDPR).
Details: [GitHub General Privacy Statement](https://docs.github.com/en/site-policy/privacy-policies/github-general-privacy-statement).

### No cookies, no tracking

This website sets **no cookies** and uses **no analytics, tracking or advertising**. Fonts,
scripts and the API reference are served from this website itself, not from third-party
servers. The search runs entirely in your browser.

If you switch between the light and the dark theme, your browser remembers the choice in its
local storage (`vitepress-theme-appearance`). This stays on your device, is never sent to us
and is strictly necessary for the function you asked for (§ 25(2) no. 2 TDDDG). You can remove
it at any time by clearing the site's data in your browser.

### Links to GitHub

Many links lead to the project's repository on GitHub (github.com). When you follow them,
GitHub's own privacy statement applies.

### Contacting us

If you write to us by email or through GitHub, we process your message and contact details
only to deal with your request (Art. 6(1)(b) GDPR where it concerns a contract or a request in
advance of one, otherwise Art. 6(1)(f) GDPR) and delete them once it has been dealt with,
unless the law requires us to keep them.

## The Ohana app

### What we receive: almost nothing

The app contains **no analytics, no tracking, no advertising** and no third-party SDKs. We, the
developers of the app, **receive no data** about you or about how you use it, except what our
push relay needs when you turn on notifications (see *Notifications in the app*) and to keep your
family's files in Finder and the Files app up to date (see *Changed files through the push relay*).
The app's privacy manifest declares no collected data types and no tracking.

The only exception is Apple's own mechanism: if you have chosen in your device's settings to
share analytics with app developers, Apple may provide us with anonymised crash reports and
usage statistics. This is controlled by Apple and by your device settings
([Apple's privacy policy](https://www.apple.com/legal/privacy/)).

### Your Ohana server

Ohana is self-hosted. Everything you enter in the app (calendar, finances, recipes,
chores, appointments, check-ups and vaccinations, chats with the assistant, account data) and your
family's documents (see *Your family's documents*) are sent **directly to the Ohana server
you connect the app to**, over the address you enter, and stored there. The **operator of that
server** (often you or someone in your family) decides how it is run and is responsible for the
data on it. We have no access to servers run by others. The server keeps each member's newest
chats with the assistant (50 unless an editor of your family sets another number in *Settings →
Assistant → Chat history*) and deletes older ones; you can delete a chat yourself at any time.

What a server sends to other services depends on what its families set up, for example:

- the **AI provider** a family chooses for the assistant (the chat, the family members' names
  and ages, the data the assistant reads to answer; if you turn it on, the events of your calendars
  and your open reminders, see *Permissions*; and, once an editor has agreed, your family's
  documents, see *Documents and the assistant*); the app asks first, see *Before anything goes to
  the AI*,
- the **provider for images**, if your family sets one up to create pictures (the assistant's provider
  or another one your family chooses): it gets the description of the picture. Today these are photos
  of recipes, so that is the recipe's name and ingredients, nothing about your family,
- a **web search provider** (Tavily or Brave) for the assistant's searches,
- **Doctolib** and **jameda** for appointment searches (the specialities, practices and places
  searched),
- **Photon** by komoot to find addresses (the address typed) and, for the *Week ahead*'s travel
  checks, where the next two weeks' events are (their locations, unless the server turned that
  off), and, when a family imports holidays, the region its home is in (the home address's
  coordinates),
- **OpenHolidays** (`openholidaysapi.org`) for the public and school holidays a family imports
  (only a country and a region, like "DE-BY"),
- the **notification services** a family sets up (Pushover, Pushbullet, Telegram, an email
  provider, ntfy) with the text of the notifications.
- **comdirect**, if a family links a finance account with its bank: the server keeps the bank
  login (the API client ID and secret, the Zugangsnummer and the PIN) encrypted and uses it only
  when someone starts a sync, to log in at comdirect on their behalf and fetch that account's
  booked transactions, which it stores as the family's transactions. The TAN you type in the app
  goes to comdirect through the server and isn't kept. Nothing else is sent to comdirect, and the
  login is never sent back to the app; removing the bank connection deletes it.
- the **backup storage** your server's operator may set up (S3-compatible storage, at a provider they
  choose or on a machine of their own): a copy of the server's whole database, of your family's
  documents with their earlier versions, and of the photos. The operator can have it encrypted with a
  key only they have; the storage's provider then sees only how many objects there are, how large,
  when they came and the days of the database copies. Without encryption, whoever can read that
  storage can read everything in it. What you delete stays there longer than on the server; see *Your
  family's documents*.

Ask your server's operator about their privacy policy.

### Before anything goes to the AI

Your family chooses the AI provider of the assistant (or none), and the app asks before it is used:

- **Each person** is asked once on each device, before the first message, letter, vaccination
  booklet or transaction of theirs goes to the AI. The app names the provider and says what is
  sent. Without your consent the app sends none of this. Importing or generating a recipe doesn't
  ask: it sends the web page or your request, nothing about your family. You can withdraw your
  consent under *Settings → Assistant*.
- **Your calendars and reminders** on the device are left out unless you turn each of them on,
  there or when you are asked. Allowing the app to use Calendar or Reminders for something else
  doesn't turn this on.
- **Your family's documents** go to the AI only after an editor of the family has agreed to it for
  the family; see *Documents and the assistant*.

When the family changes to another provider, the app asks again. The consent is kept on the device,
the one for the documents on your server, with who gave it and when. The legal basis is your consent
(Art. 6(1)(a) and, for health data, Art. 9(2)(a) GDPR). Withdrawing it doesn't affect what was sent
before.

### Deleting your account

You can delete your account in the app under *Settings → Account → Delete Account*. Your server
then deletes the account with its passkeys, access tokens, chats, your photo and your check-ups and
vaccinations. A family whose only member you
are is deleted with everything in it, its documents included. In a family with other members, what
you entered for the family stays, without your account. Copies remain in the server's backups until
those are replaced (see *Your family's documents*). A server's last administrator first has to make
someone else an administrator.

### Check-ups and vaccinations

The *Health* page works out from your family members' birthdays which check-ups (U1–U11, J1,
J2) and vaccinations are due. What you record (which check-up or vaccination, its date, a note)
is **health data**: it is stored only on your Ohana server (and in its backups), shown to your family's editors and,
for a member with their own account, to that member, and pushed as reminders (what is due for
whom) only to the editors' devices, never to a family's other notification channels. If you
**scan a vaccination booklet or U-Heft** and have agreed to the AI, the photos of its pages are sent to your server and from
there to the AI provider your family set up, with the member's name and birthday, to read the
dates; your server doesn't keep the photos, and nothing is recorded until you tick it and save.
The assistant can read and record check-ups and vaccinations like any other data of the family
(and so sends them to that AI provider when it answers about them).

### Notifications in the app

Notifications in the app are **off until you turn them on** on a device (*Settings →
Notifications on this device*). Apple delivers notifications to an app only when they are
signed with the app developer's key, which your Ohana server doesn't have. So your server sends
them through our **push relay** (`ohana-push.fa-krug.de`), which passes them on to Apple's Push
Notification service (APNs) and on to your device:

- When you turn notifications on, the app sends the relay your device's **push token** (an
  address Apple gives the app for notifications on this device), whether it is an iPhone/iPad or
  a Mac, and its network address. The relay answers with an encrypted form of that token, which
  the app gives your server. The relay doesn't store it.
- For each notification, your server sends the relay that encrypted token and the
  notification. **What a notification says is encrypted end to end**: the app makes a key that
  only your server and your device know; the relay and Apple can't read the text, the link or
  which family it is about. The relay sees the address of the sending server, the device token,
  the time and the size, keeps them only in memory while sending (and, for limiting misuse, for
  at most a day), and logs only counts and errors, never tokens or contents.
- Apple processes the token and the encrypted notification to deliver it
  ([Apple's privacy policy](https://www.apple.com/legal/privacy/)).

Besides the notifications your family set up on its server, you get one when a **chore** you
chose is due (the chores you add are chosen for you; you can change that per chore). Your server
keeps which chores you chose and which of their notifications it has sent.

The legal basis is Art. 6(1)(b) GDPR (delivering the notifications you turned on) and our
legitimate interest in keeping the relay from being misused (Art. 6(1)(f)). Turning
notifications off, signing out or deleting the app stops them; your server's operator can also
turn them off for the whole server.

### Changed files through the push relay

If your server keeps your family's documents, they show in Finder on the Mac and in the Files app
on iPhone and iPad. So that a file someone adds or changes shows on your other devices within
seconds, your server tells them through the same push relay. This works **without notifications
being turned on**: nothing is shown and your device doesn't ask.

- Once the app is connected to such a server, it sends the relay a second **push token** of your
  device, which Apple gives out for this purpose only. With it go: whether it is an iPhone/iPad or
  a Mac, that the token is for files, whether the app comes from the App Store / TestFlight or is a
  developer's build, and your device's network address. The relay answers with an encrypted form of
  the token, which the app gives your server. The relay doesn't store it.
- When files change, your server sends the relay that encrypted token and a **random identifier**,
  which the app made for this family on this device. It says nothing about the family, its name or
  its members; only your device and your server know what it stands for. The relay sees the address
  of the sending server, the device token, this identifier and the time. It learns **neither names
  nor contents** of files, nor who changed them. It keeps this only in memory while sending (and,
  for limiting misuse, for at most a day), and logs only counts and errors.
- Apple gets the token and the random identifier to wake Ohana's part of Finder or the Files app,
  which then asks your server what changed ([Apple's privacy
  policy](https://www.apple.com/legal/privacy/)).

The legal basis is Art. 6(1)(b) GDPR (keeping the family's files on your devices up to date, which
is part of what the app does) and our legitimate interest in keeping the relay from being misused
(Art. 6(1)(f)). Signing out or deleting the app stops it; your server's operator can turn the relay
off for the whole server. The files then still work, changes just show later: the app looks for
them when you open it and every 15 minutes while it runs.

### On your device

The app stores on your device only what it needs to work: the **API token** for your server and, so
the *Save to Ohana* share extension can reach it, the server's address and the selected family, and
with notifications on the key for them (in the Keychain), app settings such as the selected family
and the Reminders list for each family's shopping (in the app's preferences), a **copy of what your
server last sent** (your account, your families and the screens you opened, and what it loads ahead
in the background: calendar, meal plan, recipes and so on), so the app opens on it at once and you
can read it without a connection, changes made offline (calendar days and notes, chores) until
they're sent, and the cook view's running timers. The copy is kept in the app's cache, which the
system may empty when space runs low. Documents you open from your server are kept there too, up to
500 MB, so opening one again needs no connection. If you use the **widgets**, they load your
family's overview from the same server with the same token and keep a copy of it on your device
(today's and tomorrow's calendar, tonight's dinner, found appointments), so they can show it while
the server is out of reach; no other service or permission is involved. The names, tags and short
descriptions of your recipes are added to the device's **Spotlight** index, so you can find them in
the system search; the index stays on the device. On iPhone and iPad the app adds your family's
documents to it as well: their names, tags and, where the assistant wrote them, summaries and
keywords, whose they are and the family's name. On the Mac it adds none (see *Finder and the Files
app* for how they are found there). Signing out deletes the token on the server and on the device,
the app's copy, the documents kept there and the changes not sent yet, and removes the recipes and
documents from Spotlight; the widgets then delete their copy. The documents also leave Spotlight
when you leave the family or the server turns the knowledge base off. One thing **stays on the
device after signing out**: letters and receipts you scanned that your server doesn't have yet. The
app tries to send them before it signs out; what remains is sent once an editor of that family
signs in on this device again, and is otherwise kept until you delete the app. Deleting the app
removes the rest.

### Permissions

The app only asks for these permissions, and only when you use the feature:

- **Camera and photos:** to add pictures to recipes. The picture is uploaded to your server.
  The same for a family member's profile picture: it is uploaded to your server, which keeps it
  (at most 2048 pixels) with the part you chose, so you can change the crop later, and shows it
  only to the members of that family; removing the picture deletes both. And to scan receipts: the receipt is read on your device (Apple's text recognition); the
  picture stays there unless you keep the receipt as a PDF (see below), only the amount, date and shop you save are sent to your server.
  And to scan a vaccination booklet or U-Heft (see *Check-ups and vaccinations*).
  And to scan letters (a school letter, a notice, an invitation), or read the photos and PDFs you
  share with Ohana or open in it: the letter is read on your device the same way and the picture
  stays there unless you keep the letter as a PDF. With the assistant on and your
  consent, its text is sent to your server and from there to the AI provider your family set up, which finds the dates,
  tasks and deadlines in it (also when you attach a letter to a chat). What it finds is only
  added (to your family's calendar, or as reminders) once you choose it. If you keep a scanned letter or receipt as a PDF, its name and tags are suggested on your device
  (with Apple's on-device model where available). If your server keeps your family's documents and
  you are an editor, the PDF and its text are then **sent to your server** and become one of the
  family's documents (see *Your family's documents*). Otherwise it goes only into the folder you pick
  (the app remembers that folder on the device) or your family's linked knowledge folder (see *A
  linked knowledge folder*), and the PDF isn't sent anywhere.
- **Microphone and speech recognition:** to dictate messages to the assistant. The speech is
  turned into text by Apple's speech recognition, which may process it on Apple's servers
  ([Apple's privacy policy](https://www.apple.com/legal/privacy/)); the text is sent to your
  server.
- **Notifications:** asked when you turn on notifications on a device (see *Notifications in the
  app*), or when you start your first timer in a recipe's cook view, to tell you when it's done.
  The timer runs on the device; nothing is sent to your server. Running timers also show as a
  Live Activity on the Lock Screen and in the Dynamic Island.
- **Calendars:** asked when you turn on the sync with Apple Calendar (Settings → Calendar). The
  app reads and writes only the one calendar you pick: your family's events and day entries are
  written into it, and its events are sent to your server as events of the family (title,
  times, place, notes, a link). Which calendar and which events belong together is kept on the
  device. The sync runs on the device; your calendar account (iCloud, Google, …) syncs that
  calendar as it does any other. Stopping the sync can remove Ohana's events from the calendar;
  signing out forgets the setting.
  If you turn on **sharing your calendars with the assistant** (off unless you do), each message you
  send it also carries the **events of your calendars** from a week back to three months ahead (their titles,
  times, places, notes, repeat rules and the names of their calendars, at most 1000) to your
  Ohana server, which keeps the latest copy with the chat and sends it to the AI provider your
  family set up, so the assistant can answer about them. The assistant can't change your
  calendars on its own: it shows what it wants to change, and the app changes them on your device
  only after you tap **Apply**. You can turn the sharing off at any time (*Settings →
  Assistant*), or take the permission back in the system settings (*Privacy & Security →
  Calendars*); the assistant then no longer sees your calendars.
- **Reminders:** asked when you pick a Reminders list for a family's shopping, or when
  you add a task or deadline found in a scanned letter. For the shopping, the app
  writes what the meal plan needs (item, amount, shopping day) into that list on your device and
  keeps those items up to date; it gets them from your server, but nothing from Reminders is
  sent back for this. The family's chores stay in Ohana; they don't go into Reminders. If your
  reminders sync over iCloud, Apple stores them as it does any
  reminder ([Apple's privacy policy](https://www.apple.com/legal/privacy/)).
  If you turn on **sharing your reminders with the assistant** (off unless you do), each message you
  send it also carries your **open reminders** (their titles, notes, due dates and the names of their
  lists, at most 500) to your Ohana server, which keeps the latest copy with the chat and sends
  it to the AI provider your family set up, so the assistant can answer about them. The
  assistant can't change your reminders on its own: it shows what it wants to change, and the
  app changes them on your device only after you tap **Apply**. You can turn the
  sharing off at any time (*Settings → Assistant*), or take the permission back in the system
  settings (*Privacy & Security → Reminders*); the assistant then no
  longer sees your reminders.

With Siri and Shortcuts (*Ask Ohana*, adding to the shopping list in Reminders, adding an event,
importing a recipe), what you say is processed by Apple as for any Siri request; the result is
sent to your server, or, for the shopping list, added to your Reminders list on the device.

### Importing recipes

When you import a recipe from a web page (the *Save to Ohana* share extension in Safari, the
Shortcuts action or the address field in the app), the page's address and, from Safari on iPhone
and iPad, its text are sent to your server. The server loads the page and its photo itself when
needed and sends the page's content to the AI provider your family set up for the assistant, as
for any request to the assistant. A page shared from Safari is imported in the background: your
server keeps the request (address, text, your language) until the recipe is saved and then
deletes it, sends you a notification, and keeps a failed import for at most 7 days so you can try
it again or remove it.

### Photos set by the assistant

When you ask the assistant to use a picture from the web, your server loads the page or the picture
itself, so that website sees your server's address and no data of your family. The picture, and
the photo it replaced (so you can undo it), are kept on your server with the chat and deleted with
it, at the latest after 30 days. The assistant doesn't send your family's photos to the AI provider; a picture you
attach to a chat goes there with your message, as any attachment.

### Your family's documents

If your server keeps files (current servers with the knowledge base turned on do), your family's
documents are **stored on that server, the files themselves** and not only their text. They get
there when an editor of the family

- chooses an **inbox** on a device (*Settings → Knowledge → Inbox*): every file in that folder, and
  every file that arrives there later, is sent to your server without asking again, whatever its
  type, except what the app can't take (files over 100 MB, for example),
- had a folder **linked earlier** on a device: once your server keeps files, the app moves that
  folder's files (subfolders, folder names and tags included) to your server by itself, without
  asking, and then uses the folder as that device's inbox,
- keeps a **scanned letter or receipt** as a PDF,
- adds or changes files in the family's place in **Finder or the Files app**, or
- has the **assistant** write a note.

With each file go its name, its place in the folders, its size, date, tags and a checksum
(SHA-256). The files' **text** is read on an editor's device (Apple's PDF and text recognition) and
sent to your server too, so the family can search it. For a file that is only on the server, the
app loads it onto the device for this and deletes that copy afterwards. Documents are shown to all
members of the family; editors can leave one out, which hides it from the viewers. For a file no
device can read (a Numbers file, a ZIP, a locked PDF), the app sends a text made of its name, its
folders and its tags instead.

**Your originals:** once your server has confirmed that it has a file of the inbox or of the moved
folder, the app puts the original in the **Trash** (in iCloud Drive: *Recently Deleted*). The app
never deletes an original for good; emptying the Trash is up to you, your device and your storage
provider. A folder you share through iCloud empties for everyone who has it.

**How long your server keeps them:** until someone in the family deletes them. A deleted file stays
in the family's trash for **30 days** and can be restored or deleted for good there; when a file is
changed, its **earlier version** is kept for 30 days. With each version your server keeps who of
your family wrote it and when, which the family sees in the file's history. Deleting the family deletes all of them.
After that, copies remain for a while:

- in the server's own nightly copies of its database (the newest 14 unless the operator sets
  another number): the names, text and summaries of the documents, not the files,
- in the **backup storage**, if your server's operator set one up (see *Your Ohana server*): the
  files as well, for at least 30 more days after they are gone from the server, and as long as a
  database copy kept there still refers to them.

On your device the app remembers the inbox you chose, when it last imported and which files it
couldn't take. Removing the inbox or signing out deletes this; the files in the folder stay where
they are.

### Finder and the Files app

Your families' documents show as a place of their own in Finder (Mac) and in the Files app (iPhone
and iPad). For this the system keeps the names, folders, dates and tags of all of them on your
device, also for its own search, and the contents of those you opened. Which family of which server
a place belongs to, the family's name and your device's name are kept in the Keychain. What you
change there is sent to your server. If the same file was changed on two devices, the second
version is kept beside the first with **your device's name** (as set in the system's settings) in
its file name, which the whole family sees.

When you search in **Spotlight or Finder on the Mac**, the system also asks Ohana: what you type is
then sent to your Ohana server, which answers with the documents that contain it. It isn't sent to
us or anyone else by Ohana.

Signing out removes these places from your device. On iPhone and iPad the app asks first when
changes haven't reached the server; on the Mac the system keeps such changes in a folder, and the
app tells you where. If your device's access is ended from elsewhere (its token was removed in
*Signed-in devices*, for example), the places stay on the device without a connection until someone
signs in there again.

### A linked knowledge folder

With an **older server**, which doesn't keep files, and for a folder linked before that hasn't been
moved to the server yet, the app works as follows. If an editor chose a folder in *Settings →
Knowledge* (usually an iCloud Drive folder shared with the family), the app reads the files in it
on the device (Apple's PDF and text recognition) and sends your server, for each file, its
**text**, its name and place in the folder, its size, date, Finder tags and a checksum (SHA-256),
so the family can search it; **the files themselves stay in the folder and are not sent**. Each
time it reads the folder it also sends your device's name (as set in the system's settings, e.g.
"Anna's iPhone"); your server keeps the name of the device that read the folder last and shows it
to the family's editors in *Settings → Knowledge*. The app writes a small file
`.ohana-knowledge.json` into the folder (your server's address and the family's and folder's ids),
so another device recognises it. Your server keeps the text until the file is gone from the folder
(then for at most 30 days more) or the family is deleted. On the device the app keeps the folder
you chose, the checksums of the files it read and the texts waiting to be sent; choosing *Remove
from This Device* or signing out deletes them. The folder itself syncs through iCloud as any of
your files ([Apple's privacy policy](https://www.apple.com/legal/privacy/)).

### Documents and the assistant

Your family's documents go to the AI provider your family set up only once **an editor has agreed**
to it for the family (*Settings → Knowledge*, where the provider is named). From then on your server
sends **each document's text** there **automatically**, also of documents added later: to write the
document's summary, search words and the values it reports, and to answer questions about it. An
editor can withdraw this there at any time: nothing more is sent, pages still waiting are deleted,
and the summaries already written stay. Without it the documents can still be searched, but the
assistant doesn't know them.

With this consent the assistant can also list your family's documents and folders (their names, tags and dates, and
who wrote a file's versions) and, when an editor asks it to, file them, bring back an earlier
version or write notes.

With this consent, pages also go to the AI provider as **images**:

- An editor's device sends **every page of the PDFs
  and pictures** among the family's documents to your server as an image, automatically, and from
  there it goes to the AI provider your family set up, which writes out its text; *Read Again with
  the Assistant* on a document does the same for every page of that document. Your server deletes each image as soon as
  its text is written (or reading it failed), at the latest after 7 days.
- In a chat, the assistant may ask to look at pages of one document (a chart or handwriting its
  text doesn't hold): the device you chat on makes **images** of them, from the file on the server
  or in the linked folder, and sends them to your server, which passes them to that AI provider
  with the chat. This happens without asking (with an older server, only after you tap
  *Send Pages*). Your server keeps these images with the chat and deletes them with
  it.

### Demo mode

Without a connected server, the app shows demo data that is part of the app. Nothing is sent
anywhere.

## Your rights

You have the right to **access** your personal data (Art. 15 GDPR), to have it **corrected**
(Art. 16), **erased** (Art. 17) or its processing **restricted** (Art. 18), to **data
portability** (Art. 20) and to **object** to processing based on legitimate interests
(Art. 21). To exercise them, contact us at the address above. For data on an Ohana server, the
server's operator is the right contact.

You also have the right to lodge a complaint with a data protection supervisory authority
(Art. 77 GDPR), in particular in the EU member state of your residence, your place of work or
the place of the alleged infringement.

## Changes

We update this policy when the website or the app changes. The current version is always on
this page; its history is in the
[repository](https://github.com/fa-krug/ohana/commits/main/docs/legal/privacy.md).
