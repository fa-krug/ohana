# The app

Ohana's only client is a native app for **iPhone, iPad (iOS/iPadOS 26)** and **Mac (macOS
26)**, written in SwiftUI. It has no data of its own: every screen reads and writes your
server's API. Its source is in [`apple/`](../apple) under the Mozilla Public License 2.0.

## The demo

Before you connect a server the app shows a **demo family** with made-up data, so you can look
around. The demo is read-only and never talks to the network; a banner above every page
connects your own server.

## Connecting your server

1. Tap **Connect your Ohana server** and enter the address, e.g. `ohana.example.com`. Pasting
   any link of the server works too, an **invite link** included: the app takes the server and
   the invite from it.
2. The app checks the server (`/api/v1/server`) and refuses one that is too old for it.
3. Your server's sign-in page opens in a browser sheet. Sign in (passkeys work there, or create
   your account from an invite) and confirm **Connect**.
4. The app receives its own **API token** and keeps it in the Keychain. It shows under
   *Settings → Account → Signed-in devices* as "&lt;device&gt; (app)"; removing it there, or
   *Sign out* in the app, ends it.

For a server on your own network without HTTPS, use its address with `http://` (e.g.
`http://192.168.1.20:8000`) and sign in with a password.

## Offline

The app keeps a copy of what your server last sent: your families and every screen you opened
(the overview, the calendar, the meal plan, recipes, finances, appointments,
past chats, and the documents you opened). Shortly after it starts it also loads the selected family's main screens and the
recipes of the current meal plan in the background (on Wi-Fi or mobile data, not in Low Data
Mode), so they're there before you open them. It opens on that copy at once and asks the
server behind, quietly. Without a connection the copy stays readable and is replaced as soon
as the server answers again; only an error the server answers shows, as a message at the top.

Some changes work offline too and are sent when you're back online, even after quitting the
app: **calendar days and notes**, and **chores** (new, changed, deleted or ticked off). If the
server refuses one (say, a type was deleted meanwhile), the server wins: the change is dropped,
a message says so, and the screen shows the server's state. Other changes need the server. Signing out removes the copy and the
changes not sent yet.

## Covering days

A type with the role *Needs cover* (e.g. "Day care closed") marks weekdays someone has to look
after the children; a *Covers* type (e.g. "Vacation Dad", "Grandma") covers them. A covering type
can be set to *Only when covering* (Settings → Calendar → the type): its days then show only where
they cover a day that needs cover. You can enter a whole stretch when someone is available, and the
calendar's days show them only where they're needed. The other days stay saved and counted, they
just aren't shown in the calendar, the overview or Apple Calendar; select such a day and the type
is listed there as usual.

## Apple Calendar

Settings → Calendar → *Sync with Apple Calendar* links the family's calendar with a calendar of
Apple Calendar on this device: an iCloud, Google or Exchange one, or a new one named after the
family. Events go both ways, edits and deletions too (when both sides changed an event, Ohana's
wins): events over several days keep their days, a repeating event stays one repeating event
with its rule, and an occurrence changed or deleted on its own on one side is changed or deleted
on the other. The day entries (vacation, holidays, …) go to Apple Calendar as all-day events
over each run of days. Entries that mean the same share one event: who needs care ("Closed (Mia,
Leo)"), who covers it ("Vacation (Ann), Off (Bob)"), days off; where someone's days start or end, a
new event does too. Deleting one there takes those days out of Ohana too, for everyone it names;
other changes made to them there are put back. It covers a month
back and a year ahead, and runs while the app is open: at launch, when it comes to the front,
every 15 minutes, and when either side changes. Viewers only get the family's events, nothing
goes back. Several devices can sync into the same iCloud calendar without copying events twice.

## Holidays

In Settings → Calendar an editor can import the public and / or school holidays of the family's
region as day entries ("Holiday", "School holidays"), this year's and next year's, kept up to
date by the server. The region comes from the home address, or pick one. Days you delete stay
deleted; turning a kind off removes its days from today on.

## Families, roles and modules

- If you're in several families, switch between them in the menu at the top of the sidebar (iPad
  and Mac). On iPhone the family page sits behind the tabs, as in Mail: tap the family button at
  the top left or swipe in from the left edge. It lists your families and opens appointments,
  chores, *Scan letter* and the settings.
- **Viewers** see everything but can't change anything; the app hides the editing controls.
- Modules the server turned off disappear from the app.
- On iPad and Mac you can drag a recipe onto a day of the meal plan, a meal onto another day, or a
  calendar event onto another day.
- Not sure what a button does? Long-press it for a tip (on the Mac, hover over it).

## Members, colors and photos

Settings → Household lists the family. Tap someone to open their page: pick their **color**
(entry types and chores show in it) and their birthday. Tap the big picture to add a **photo**,
then pinch and drag to choose what shows in the circle; tap it again later to change the crop,
or use its menu to choose another picture or remove it. You change your own; editors change
anyone's, including the people without an account.

## Shopping in Reminders

Ohana doesn't keep a shopping list of its own. The meal plan works out what each shopping day
needs, and the app writes those items into a **Reminders** list you pick in the meal plan (per
family, on each device), each one due on its shopping day. Tick, edit and add items in
Reminders, or share the list with the family over iCloud. When the meal plan changes, the app
updates the items it wrote; what you changed or deleted yourself stays as it is. Viewers can use
it too.

## Chores

Chores shows one day at a time, in **Morning**, **Day** and **Evening**, with what's overdue on
top of today; move between days with the arrows or the date, or see *All Chores*. Tap the circle
to tick a chore off (a repeating one for that day) and the bell to choose whether it notifies
you. New chores ask for whom, when (a part of the day, or a time), how they repeat and who gets
the notification. Changes show at once and are sent in the background, offline too. A chore's
notification opens its day. *Settings → Chores* sets when the morning, the day and the evening
start (07:00, 12:00 and 18:00 at first): a chore's time puts it in its part, and a chore without
a time is due when its part starts.

## Check-ups and vaccinations

**Health** works out from each member's birthday which check-ups (U1–U11, J1, J2) and
vaccinations (the STIKO calendar: children's by visit, and for adults tetanus every ten years,
flu and COVID-19 each autumn from 60, optional before …) are due, coming or done; nothing to set up but the
birthdays. Flu and COVID-19 before 60: record a shot and Ohana reminds you each autumn; mark a
season skipped to stop. On top is what's **due now** across the family: swipe to the right for *Done Today*,
or tap to pick the date (or *Date unknown*), mark it skipped or add a note; *Find an
Appointment* asks the assistant to start an appointment search. A member's page lists their
check-ups and vaccinations. Windows that closed before anyone recorded them show quietly as *Not
recorded*, never as overdue: **All Done** marks them all at once, or **Scan Booklet** photographs
the vaccination booklet or U-Heft and lets the family's AI read the dates, to tick and save.
**Add Vaccination** records one the schedule doesn't have (FSME, hepatitis, travel vaccines …):
its name, when and a note; each dose is added on its own and they're listed under its name, also
for a member without a birthday. Switch on *Remind of the Next Dose* and pick the day (or an
interval: in 1, 3, 5 years …): from then it's due with a notification, and *Done Today* sets the
following one after the same interval. A
notification comes when something becomes due and four weeks before a check-up's window closes:
grown-ups with an account get their own (and only they: "Your vaccination: Flu"), the editors those of the children and of
the people without an account. Editors see everyone, a viewer only themselves. The booklets and your doctor decide; Ohana
only reminds.

## Syncing an account with its bank

Instead of importing CSV files, a finance account can fetch its transactions from the bank
itself. For now the bank is **comdirect** (its free REST API for private customers); others can
be added later. Editors link an account in its settings; everyone in the family sees when it
last synced.

**1. Turn on comdirect's API access.** Log in to the [comdirect online
banking](https://www.comdirect.de), open **Verwaltung → Entwicklerzugang** and activate the
access to the REST API. You get a **client ID** (it starts with `User_`) and a **client
secret**: treat the secret like a password. Use **photoTAN push** as your TAN method if you can
(approving the login in the comdirect app is all a sync then asks of you); a photoTAN graphic or
an SMS TAN work too.

**2. Link the account.** In the account's settings, choose *comdirect* and enter the client ID,
the client secret, your **Zugangsnummer** and your **PIN**. If you have more than one account at
comdirect, add the **IBAN** of the one this account stands for; without one, Ohana takes your
only Girokonto. The server keeps these details encrypted and never sends them back to the app:
to change them, enter the new ones, empty fields keep what's stored.

A comdirect **Visa credit card** can be an account of its own: link it the same way, with the
same login, and type its **card number** in the field *IBAN or card number*. The last four digits
are enough, and a masked number as on your statement (`4871 78XX XXXX 0175`) works too; Ohana
keeps only those four digits. Its transactions are dated by the day of the purchase, with the shop
as payee. If the Girokonto is linked as well, the monthly card bill (*Visa-Kartenabrechnung*)
pairs up as a transfer between the two. A **debit card** (Visa-Debitkarte) needs nothing of its
own: its payments are on the Girokonto already.

**3. Sync.** In *Settings → Finance*, swipe the account to the right (or touch and hold it; on the
Mac, right-click it) and choose *Sync*; the finance page's menu syncs all linked accounts at once
(below). Your server logs in at comdirect, which asks for a TAN:
approve the login in the comdirect app, or scan the photoTAN graphic the app shows and type the
TAN (an SMS TAN the same way). The server then fetches the **booked** transactions and adds the
new ones, with payee and purpose; transfers to and from the family's other accounts are linked
on the way, and split bookings with their parts, as after a CSV import. When you close the
sync's sheet, the new transactions are sorted into categories (with the assistant on): like
similar earlier ones, the rest with the AI if you allowed it. Pending transactions come once
they're booked.

- The first sync of an empty account goes two years back. An account that already has
  transactions (from CSV files, say) only gets the ones after its latest, so nothing comes
  twice. Later syncs look two weeks back from the last booking they brought, for late bookings;
  what is there already is recognized.
- **Import All Transactions** (in the account's settings, for an account that is linked) brings
  in the bank's whole history once, e.g. after you imported CSV files first. A transaction
  already in Ohana with the same day and amount as one of the bank's is kept as it is (text,
  category, note) and from then on counts as the bank's, so it never comes twice; only the
  others are added. At the end Ohana says how many it kept, added, and how many of the
  account's transactions the bank doesn't list: those stay untouched, but they may be
  duplicates from a CSV file worth a look. comdirect gives a credit card's newest 500 bookings
  only.
- Every transaction shows where it came from: a bank icon for the bank's, a document icon for a
  CSV file's, none for one entered in Ohana. The list's *Origin* filter shows one kind; *Not
  from the bank* after a full import are the ones the bank doesn't list. You can also ask the
  assistant, e.g. "list the giro account's transactions that aren't from the bank" and then
  "delete them" (it asks before deleting; the change can be undone).
- **Sync All Accounts** (with a single linked account *Sync* and its name: in the finance page's *More* menu on
  the iPhone and the Mac, *Add from* on the iPad, the Finance menu on the Mac, ⇧⌘R) syncs every
  linked account at once. Accounts linked with the same login (the Girokonto, the Tagesgeld and
  the Visa card, say) need **one TAN** for all of them: Ohana syncs them one after the other
  within that login. If the TAN isn't confirmed, the others of that login stop too, without
  asking comdirect again.
- A sync within about 20 minutes of the last one (of any account with the same login) usually
  needs no new TAN.
- comdirect **locks the online banking** after five TAN requests without a confirmed TAN in
  between, or three wrong TANs. So Ohana never asks twice by itself: a wrong TAN ends the sync,
  and after three requests in a row that weren't confirmed it won't start another one until you
  have logged in once on comdirect's website with a TAN (or saved the bank connection again).
  A refused PIN, too, stops the syncs until the connection is saved again. These guards are the
  login's: they hold for every account linked with it, and saving one of them lifts them.
- A linked account takes no CSV files. Unlinking keeps its transactions.

## Search

The search tab (🔍, at the end of the iPhone's tab bar and at the top of the sidebar; ⌘K on the
Mac and iPad keyboards) looks through every module at once: recipes, calendar events and notes,
transactions, appointment searches, the people of the family and your own assistant chats. Every
word you type has to appear (upper case and accents don't matter, so `muller` finds *Müller*); a
result opens where it lives, a transaction in its editor.

## The assistant

The round ✨ button at the bottom right of every page opens the assistant over what you're looking
at (⌘J on the Mac and iPad keyboards, ⇧⌘J for a new question); tap it again to close it. On the Mac it's also in the menu bar,
and *Ask Ohana* is available as a Shortcut and to Siri.

If you let the app use Reminders, the assistant can read your open reminders (any list) and
suggest changes to them, such as adding groceries to your shopping list. With access to your
calendars it sees your Apple Calendar events and can suggest new ones or changes. It never changes
either by itself: the chat shows what it wants to do, with **Apply** and **Don't apply**.

The paperclip attaches a scanned letter: the assistant lists its events, tasks and deadlines, and
you tick which to add.

When a document's text isn't enough (a chart, handwriting, a form's layout), the assistant can
ask to **look at its pages**. The app sends them as pictures by itself (with an older server,
after you tap **Send Pages** on the card in the chat). Without a page number it sends the whole document (up to 30 pages at a time, fewer for a
model with a small context window).

Each member keeps their newest 50 chats; starting another deletes the oldest. Editors set the
number for the whole family in *Settings → Assistant → Chat history*. The pages sent in a chat go
with it.

With the family's documents on the server, the assistant can also **file them**: ask it to sort what
came in, rename or tag files, or put them in the trash. It can write **notes** too
("write down how to bleed the radiators, tagged Home"), Markdown files among the documents. Both happen at
once, and you can undo them in the chat. For viewers, and with changes turned off, it only looks.

Editors can have the assistant set **photos**: of a recipe, of the family or of a member. Attach a
picture ("use this for Mia"), give the address of one, or ask it to find one for a recipe; your
server downloads it. You can undo it in the chat for 30 days.

## Letters and scanning

*Scan letter* (in the family menu, as a Shortcut, or by sharing a photo or PDF with Ohana) scans a
letter with the camera; on the Mac you pick photos or a PDF. The text is read on the device. The
review suggests a name ("date_Person_Title"), the date, **whose letter it is** (tap a family member
to add or remove them; with nobody ticked it stays nobody's) and tags (only ones you already use), and saves the letter as a **searchable PDF** among the
family's documents on your server. With the assistant on, editors also see the **events, tasks and
deadlines** found in it, ticked and editable: *Done* adds the events to the family's calendar and
the tasks and deadlines to Reminders. Receipts scanned in Finance can be kept as PDFs the same
way.

Without a connection the scan waits on the device and is sent later, even if you quit the app.
Viewers, and everyone on a server without the
knowledge base, pick a folder on the device instead. A file there has only tags, so whose
letter it is is suggested as a tag.

## Knowledge base

**Knowledge** (on iPhone in the family menu) is the family's paperwork: contracts, letters,
medical reports, manuals. The files are on **your server**. Everyone in the family sees them, in
Ohana and in Finder or the Files app; editors add and change them. You find a document by its
name, by what it says, or by asking the assistant.

### The inbox

An inbox is a folder on your device that empties itself into Ohana. Choose one in *Settings →
Knowledge → Inbox*, for example the folder your scanner app saves to. From then on **everything in
it is imported**, without asking again:

1. Ohana waits until the file is complete, then sends it to your server.
2. Once the server has confirmed it, the original goes to the **Trash**. Ohana never deletes it
   for good.

Subfolders' names become tags in Ohana. The same file twice is stored once. If
another file has the name already, the new one gets a number.

**When it imports:** on the **Mac** as files arrive, as long as Ohana is running. On **iPhone and
iPad** when you open Ohana, and now and then in the background (iOS decides when).

**What stays in the folder:** hidden files, empty files and unfinished downloads are left alone.
*Files that stayed* lists the rest with the reason: files over 100 MB, packages of several files
(compress them first), files that can't be read, or that your server didn't take. If a place has
no Trash, the file is imported and stays where it is. Without a connection everything waits and is
tried again.

Each editor can have an inbox of their own, one per device and family. Choose a folder just for
this: your home folder, all of iCloud Drive and Ohana's own place aren't allowed. *Remove from
This Device* ends it; the files in the folder stay.

### New

What the inbox brought is marked **New** until an editor has opened it. Tap *New* above the list
to see only those. Ohana gives new files tags your family already uses when they fit, and on the
document it suggests a better name: tap **Use Name** or **Add Tags** to take it. *Mark as
Reviewed* (press and hold, or swipe right) takes the mark away without opening the document.

### Moving from a linked folder

If your family used a shared iCloud folder for Knowledge before, an editor's device that has it
linked **moves it to the server by itself**, once: every file, in subfolders too, with its tags
(and its folders' names as tags). The documents keep their text, summaries and tags (nothing is read again), and answers in
old chats still find them. Each original goes to the Trash after the server has confirmed it. While
it runs, *Settings → Knowledge → Inbox* shows the folder with *Moving to the server*; it goes on by
itself after a lost connection or a restart. If another device is already moving the folder, it is
left to that one.

When nothing more can be moved, the folder becomes that device's **inbox** (unless one was chosen
already): what stayed in it is listed with the reason and imported later, like anything you put in.

- **The shared folder empties for everyone who has it.** Tell the others.
- **Set up the server's backup first** ([how](/self-hosting#backup-to-s3-compatible-storage)).
  From now on the server has the only copy.
- **Don't empty the Trash right away.** Wait until the server's backup has run (an administrator
  sees it in *Settings → Administration → Server → Backup*), open a few documents, then empty the Trash.

### Finder and the Files app

Each of your families has a place of its own in **Finder** (in the sidebar) and in the **Files**
app (under *Browse*). Open, drag in, rename and tag files there. There are no folders: every file is at the top, and tags take their place (a folder can't be made there). Changes go to the
server and show on the others' devices, usually within seconds. *Show in Finder* or *Show in
Files* on a document takes you there.

- On iPhone and iPad the place is **off at first**: open Files, tap it under *Browse* and turn it on.
- Whose a document is shows as tags too, after its own tags: one per person. Add a family
  member's name as a tag and the document is theirs; remove it and it no longer is. A new file, a scanned letter or a file from the inbox tagged
  with a member's name is theirs the same way.
- Tags show in the family's colors. Editors pick a tag's color in *Settings → Knowledge → Tags*
  (touch and hold a tag, or right-click it, then *Color*); every family member's Finder and Files
  show it. A tag added in Finder with a color the family hasn't given it yet keeps that color for
  everyone; the family's color wins otherwise.
- Viewers can open and copy files there, not change them.
- If two people change the same file at once, nothing is lost: the second version gets a name of
  its own, with the device and the time in it.
- A deleted file goes to the family's trash. Emptying the Trash in Finder or
  Files doesn't delete it for good: it stays in *Recently Deleted* in Ohana for its 30 days. (Files on iPhone
  says it would be deleted from all devices; that text is Apple's and doesn't apply here.)
- Packages, links and files over 100 MB can't be stored: they stay on your device with a note.
- The Mac's Spotlight and Finder's search also find documents by what is in them. On iPhone and
  iPad Spotlight knows their names, summaries and search words.
- Signing out takes the place away. If something hasn't reached the server yet, Ohana tells you
  first (iPhone, iPad) or where the Mac keeps it.

### Deleted files

Deleted files are in **Recently Deleted** (Knowledge → More) for **30 days**: restore them, or
delete them for good.

### Earlier versions

When a file is changed, in Finder or Files, by the assistant or on another device, the server keeps
its earlier version for **30 days**. *History* in the document's menu lists them, each with when it
was written, by whom and its size. Tap one to open it, or share it. Editors can **Restore** one: it
becomes the current version, and the one before stays in the history, so you can go back again. For
changes from before your server had this, only the file's own date is known. The assistant can list
and restore versions as well.

### Reading and the assistant

An editor's device reads the text of every document, so it can be found. Files that came from
elsewhere (Finder, another device) are read by the next editor's device that has Ohana open. Scans
without text are read too: a page lying on its side is turned first, and tables (a timetable, say)
keep their rows and columns. A file no device can read (a Numbers or Pages file, a ZIP, a locked
PDF, a scan without recognisable text) is known by its name, folder and tags, so search and the
assistant still find it. A Word or OpenDocument file read on an iPhone or iPad is known by its name
too, until an editor's Mac reads its full text, which then takes the name's place.

With the assistant set up, the family's AI reads them too, by itself: it writes each document's
summary, its facts and search words (so a timetable is found as "Stundenplan" or "Schulschluss"),
and every page of PDFs and pictures goes to it as an image, which it writes out, handwriting and
tables too. That is one request to your AI provider for each summary and each page. A lost
connection or closing the app only pauses it. *Settings → Knowledge → On the Server* shows how many
files there are, how many are new and how many are still being read.

### The documents

The page lists the documents newest first with their date, whose they are, their tags and a short
summary. Narrow the list by person or tag. A document shows its summary and the facts in
it, each with the passage it comes from, and its text page by page.

- **Open Original** opens the file itself, a PDF at the page of the fact you tapped, with its
  passage marked. Files you opened are kept on the device for the next time.
- **Share** hands the file to the system's share sheet: send it, print it, save a copy elsewhere.
  It is also in a document's menu in the list (press and hold), and beside *Open Original* on a
  source of the assistant. Viewers can share too.
- **History** shows who changed the file and when, see [Earlier versions](#earlier-versions).
- **Rename**, **Move**, **Tags** and **Move to Trash** are in the document's menu (editors).
- **Read Again** reads the file once more, *Read Again with the Assistant* also has the family's
  AI read every page (pages it wrote out are marked).
- **Leave Out** keeps a document out of the knowledge base. The file stays, but viewers no longer
  see it, in Finder and Files neither. *Show Left Out* lists those.

**Several at once:** *Select* (Knowledge → More), tap the documents, then *Share*: up to 50 files
with 500 MB together. If one can't be loaded, Ohana names it, and you can share the others. On iPad
and Mac you can also **drag** a document out of the list into Mail, Finder, Files or another app.
What you opened or shared before works without a connection, too.

The assistant answers from the knowledge base too, and names its sources: a small number after a
statement, and a list of the documents below the answer. Tap one to read the passage, open the
original at its page or show the document; the search tab finds documents as well.

### With an older server

A server from before this feature doesn't keep files. The app then works with a **linked folder**
as before: choose the family's folder (usually in iCloud Drive) in Settings → Knowledge on each
device; the files stay there, only their text goes to the server, and scans are saved into it.
Once the server is updated, the folder moves to it by itself (see
[Moving from a linked folder](#moving-from-a-linked-folder)).

## Recipes from the web

In the recipe list, *Import from Web* takes a page's address and saves the recipe on *Want to
try*. In Safari, share the page to **Save to Ohana**: it tells you whether the page is a recipe,
then hands it to your server and closes. The recipe shows as a placeholder until it's ready, and
you get a notification; a failed import stays there to try again.

## Siri, Shortcuts and Spotlight

Shortcuts and Siri can **ask Ohana**, **add to the shopping list** (a reminder in the family's
list), **add an event**, **import a recipe** and **scan a letter**, most without opening the app.
Your recipes are in Spotlight, and so are the family's documents. The cook view turns durations in
a step into **timers**, with a notification when they're done and, on iPhone, a Live Activity on
the Lock Screen.

## Widgets

Add Ohana's widgets to the Home Screen, the Lock Screen (iPhone and iPad) or the Mac's desktop:
**Today** and **Tomorrow** (calendar, events, birthdays), **Tonight's dinner** and
**Appointment found** (the earliest slot your searches found). They show the family
selected in the app, load it from your server with the app's token and refresh on their own; a
tap opens the same thing in the app. Before you connect a server they ask you to open the app.

## Notifications and links

Turn on *Settings → Notifications on this device* to get Ohana's notifications in the app, and
mute the families you don't want to hear from on this device. They go through fa-krug's push relay,
encrypted so that only your device can read them; what is sent is chosen per family under
*Household → Notifications* (and per appointment search, and per chore by its bell). A tap opens
the place it's about. Your server's operator can turn the relay off
([configuration](/configuration)).

The channels your family set up (Pushover, Pushbullet, Telegram, email, ntfy) get notifications
too. Their links (`https://<your server>/f/…`) open a page with an **Open the app** button that
opens the same place in the app.

## Passkeys and your account

Adding a passkey, and changing the email of an account without a password, happen on your
server's own site (passkeys are bound to its domain): the app opens the page in the same browser
sheet and comes back when you're done. Personal **API tokens** for your own scripts are under
*Settings → Account*.

## Building it yourself

You need Xcode 26 or newer and [XcodeGen](https://github.com/yonaskolb/XcodeGen):

```bash
brew install xcodegen
cd apple
xcodegen generate
open Ohana.xcodeproj
```

The schemes **Ohana** (iOS/iPadOS) and **Ohana-macOS** build the two apps from one source
tree. Signing, tests and releasing: [apple/README.md](../apple/README.md).
