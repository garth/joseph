# Using Joseph

What you see and do in the web app: logging in, talking to Joseph, tasks, files, memory, widgets, schedules and the editor. [setup.md](setup.md) covers installing and running the server, and [configuration.md](configuration.md) its settings.

## Log in

Every page needs a logged-in browser. There are two ways in.

### A link from the terminal

On the machine the server runs on, as the user it runs as:

```sh
joseph login
```

It prints a QR code, the same address as text, and a short code such as `RCNB-C2YG`. The three are one login, which works once, for five minutes.

- On a device with a camera, press **Scan QR code** on the login page and point the camera at the code. The page logs in as soon as it has read it.
- Scan the QR code with a phone's own camera, or paste the address into a desktop browser, and press **Log in**.
- Or type the short code into the **Code** box on the login page. Capitals and the dash do not matter, and the whole address can be pasted there too.

In the installed app, log in from the app's own login page, with **Scan QR code** or the short code. A phone keeps an installed app's logins apart from its browser's, so a link opened in the browser logs in the browser and leaves the app logged out.

**Scan QR code** shows only on a page opened over HTTPS (or on `localhost`), in a browser that has a camera to use. The browser asks the first time whether the page may use the camera. The pictures are read on the device and are not sent anywhere; only the login goes to the server. The camera turns off when a code has been read, when you cancel, and when you leave the page or switch to another app. The scanner takes a login for the address the page is at and nothing else, so when the QR code holds another address, type the short code or give `joseph login` the address you use.

- With the module's default account, run it as that account: `sudo -u joseph joseph login`.
- The address in the link is the one the server is configured with (`url`, or `host` and `port`). To use another, give it: `joseph login https://joseph.example`.

### A password

Once logged in, open **Settings** (the cog in the header, or Settings in the menu on a phone) and set a password of at least 10 characters. After that the login page also takes the password, so you can log in when you cannot reach the terminal. There is no password until you set one, and you can remove it again. Five wrong passwords in a row start a wait of 30 seconds that doubles with each further one, up to an hour. Wrong login codes count with them, and so does a wrong current password in the settings. While a wait runs, a fresh link from `joseph login` still logs you in, whether you open it or paste it into the code box. A pasted link must be the whole link and nothing else; anything more is taken as a code.

### Logging out

**Settings** (the cog in the page header, or Settings in the menu on a phone) lists every logged-in browser, with how each logged in (a login link, a login code or the password), and can log any of them out, the one you are using included. A device that is logged out loses everything it has open at once: its pages, the terminals of tasks, a dictation, the editor and a download of a task's file. What runs in a task's terminal goes on running.

A device that is not used for 30 days is logged out by itself and has to log in again. Opening a page counts as use, and so does a tab left open or the Android app staying connected, so a device you use is never logged out for its age. The app receives its notifications over that connection, so a phone that is switched on with the app [connected](android.md#connecting-the-phone) stays logged in, even if nobody opens the app. A lost phone has to be logged out by hand: in **Settings** on another device, press **Log out** beside it under **Logged-in browsers**. A browser that only receives notifications keeps no connection, so if it is not opened for 30 days it is logged out, and gets no more. An unused device that is logged out restarts the editor, as any logout does, which closes the terminals open in it.

### When a new device logs in

Each time a browser or the app logs in, by a link, a code or the password, your other devices are told:

- Every device with notifications turned on gets a notification within about ten seconds, even while you are using Joseph, since the login may not be yours. It leads with how and when, then the name the browser gave, for example "New login with the password: at 14:32 CET on 15 December, from a browser reported as Chrome on Linux (ID 3f2a9c1b)". The ID is the start of the device's own, and **Settings** shows it beside each browser under **Logged-in browsers**, with the same login time, so you can tell which one to log out when two report the same name. The time is on the clock of your devices that were logged in already. Pressing it opens **Settings**, and if Settings is already open the new browser appears in its list straight away. Several logins close together come as one notification that names the first three by ID and counts the rest, and after one has gone the next waits at least a minute. A device that was logged in when the login happened is told even if it was logged out straight afterwards. A browser whose push service cannot be reached is tried again for a day, so a notice can come late, and after a restart of the server the same one can come again.
- Every page that is open shows the same as a notice at the top. If another login comes while it is still showing, it is added to that notice. The Android app shows it there too, and gets the notification as well once it is [connected](android.md#connecting-the-phone) with its notifications on.
- A page opened later, or one that lost its connection for a while, shows the logins of the last day that this device has not yet shown on screen. A notice that arrived while the page was in the background, or that a page lost its connection before showing, counts as unseen until a page of this device is on screen with it.
- A login that no device could be told of, because none had notifications on or none could be reached, is also shown when you next log in, even though your new login came after it. So if you were logged out and log in again, look at the notice: it may be about a login that was not yours. After a day it is shown only until one device has had it on screen.
- A device that logged in while the server restarted is still told of once the server is back.
- If someone logs the Android app out from another browser, the app warns you with a notification of its own, since the login warnings meant for it are dropped with it. When the app's connection ends for another reason, such as logging out in the app itself, it says only that the phone is no longer connected.

The device that logged in is not told. If the login was not yours, log that device out under **Logged-in browsers** in **Settings**, and change the password if it was used. The notice holds the way in, the time and the browser's name, and nothing of the link, the code or the password. A first login on a new server tells nobody, because there is no other device. The second device you log in shows it.

Trust the way in and the time, which come from the server. The name does not: it comes from what the browser says about itself, and whoever logs in can make it say anything, the name of one of your own devices included. So "reported as Chrome on Linux" at a time you were not logging in is a login to look at, whatever the name.

It tells you of a login and cannot stop one. It is told of a new device: someone who copies the session cookie of a browser that is logged in already uses that browser's device, and nothing is announced. What it does not cover is in [What a task can reach](setup.md#what-a-task-can-reach).

## Notifications and installing the app

Open **Settings** on the device and choose **Turn on notifications**, then **Send a test**. You are notified when Joseph says something to you and when a task is waiting for your decision, but only while you are away. A notification passes through your browser's push service and shows on a locked screen, so anything in it that looks like a password, token or key is replaced with `[redacted]`, and a message that cannot be checked in time arrives as "New message from Joseph". As long as you are using Joseph on any device, no device is notified. A page counts as in use while it is open, on screen, and you touched it (a click, a key, a touch, the mouse or the scroll wheel) within the last two minutes; `JOSEPH_IDLE_WINDOW` changes that. A page that is hidden behind another tab or app, a locked phone, or a window left untouched for longer does not count, and neither does a page whose browser has closed or lost its connection.

When the last page in use stops counting, you get one notification for what arrived in the meantime and you have not seen: the messages from Joseph that came while no page in use showed the conversation, and the decisions that are still waiting. A single item comes as it would have; several come as one notification that opens the dashboard.

Even while you are away, a device that has the news on screen is not notified: the dashboard for a message from Joseph, and the dashboard or the task's own page for a decision.

- Browsers only allow this on a page loaded over HTTPS or from `localhost`.
- On an iPhone or iPad, first add Joseph to the Home Screen (Share, then Add to Home Screen, with "Open as Web App" switched on where the sheet offers it), log the installed app in with the short code from `joseph login`, and turn notifications on from there.
- The server needs to reach the browser makers' push services on the internet.
- The Android app has notifications of its own, which need no push service: see [Connecting the phone](android.md#connecting-the-phone).

### Keeping the screen on

Joseph leaves the screen to your device's own timeout unless you ask it otherwise. To keep the screen on, open **Settings** and, under **Screen on this device**, tick **Keep the screen on while Joseph is open**. It is off until you do, on every device, including one that had Joseph before the setting was there. The choice is kept in the browser, so each device has its own, and it takes effect at once.

With it on, the screen stays on only while Joseph is in front. The web app lets go when the page is hidden (another tab, another app, a locked screen) and asks again when you come back. It uses the browser's Screen Wake Lock API, in the Android app as in a browser. A browser without it says so under the setting. A browser can also refuse, or stop, as it may in battery saver or low power mode: the box stays ticked, the line under it says what happened, and Joseph tries again when you next come back to it, or when you untick the box and tick it again. On an iPhone or iPad the installed Home Screen app needs iOS 18.4 or later; before that, Safari honoured the request in a tab but not in the installed app.

Whether it is ticked or not, the screen stays on while you dictate: while Joseph is listening, and while it works out the text. As soon as the dictation ends, is cancelled or fails, your device's own timeout applies again. This needs the same browser support, and a browser that refuses, as it may in battery saver, can still let the screen turn off. A dictation then stops on a phone or tablet, and what was said up to then goes into the box, unsent. No message is shown for that unless the setting is ticked, and then only under the setting.

The screen also stays on while a reply is [read aloud](#reading-replies-aloud), until the reading ends or you stop it. The same goes for a quick answer over the lock screen: the screen stays on while Joseph's server works it out and while the app reads it to you.

With the setting off, a screen that times out at any other time does what locking the phone does. A push-to-talk button that the app or the page catches works only while Joseph is on screen.

Any browser that supports it offers to install Joseph as an app.

On a phone Joseph uses the whole screen: the conversation and the task list scroll right up under the status bar and down to the bottom edge, under the glass of the header and the message box. On an iPhone this needs the app to be added to the Home Screen after the change that brought it (December 2026). iOS reads how the app treats the status bar only when it is added, so an app added before then has to be removed from the Home Screen and added again. In the light theme the status bar's white text sits on a dark strip. The Android app (below) does the same under clear status and navigation bars, whose icons turn dark in the light theme. In the web app installed from Chrome on Android the page stops below the status bar, which is painted the page's own lavender or dark purple to look like the iPhone's; it takes the colour from the page each time it loads.

On a phone the header holds only the menu button and the Joseph icon on the left (the icon goes to the conversation from every page), the server's CPU and memory, the widgets and usage buttons and, on the main page, the tasks button. The menu button opens a menu that slides in from the left with a link to every page: Home, Server status, Schedules (with the schedule that runs next), Workspaces, Memory, History and Settings; Schedules, Workspaces, Memory, History and Settings open their overlays. A tap outside it, Esc, its close button or a link closes it.

## Tell Joseph what to do

The dashboard is a conversation with Joseph. Joseph does no work itself: it hands each piece of work to a task and reports back. What it says is shown as formatted Markdown. The conversation stays at its end as messages arrive. While you are scrolled back it stays where you are, and a button at the bottom goes to the latest message and counts what has arrived since. A task's log does the same. The list beside the conversation shows the tasks, twenty to a page; a task's page has its terminal, its log, a box for sending it a message, and Cancel and Archive. Each task in the list shows how long it has run, or how long it took once it has ended, and when it started, in your time zone. The time is time on the clock from the start to the end, so time a task spent waiting for an answer counts. A task that is still in the queue says **waiting to start**. The task's page gives the start and the end to the second, and how long the task was queued if it had to wait. Web addresses in the log are links.

A long conversation is drawn a part at a time. The page shows its latest hundred messages, and the hundred before them come in as you scroll up towards the first one. **Earlier messages** at the head of the list loads them too, for when scrolling does not. Where you are in the list stays put as they arrive. A topic's or a task's messages are drawn the same way, and every one of them can be reached. The line on one of your replies that quotes Joseph's message still leads to that message, and the page loads back to it if it has to. A page that lost its connection for a moment, or that you come back to from another app, keeps the messages it had loaded, so you are where you were, and what arrived meanwhile is at the end. A reload starts from the latest hundred again, and so does a page that connects again with more than a thousand messages loaded.

Two things follow from drawing a part at a time. The scroll bar shows how far you are through what is loaded, which is less than the whole conversation until you have gone all the way back. And your browser's own find (Ctrl+F, or Find on Page on a phone) looks only through the messages that are loaded, so it does not find a word in an older message until you have scrolled back that far. To look through the whole conversation, use the search in the **History** overlay, described below: it covers this conversation as well as the earlier ones, and a hit opens the conversation at that message.

At the top of the list, above the groups, **Needs you** gathers everything that waits for you, whichever project it belongs to: Joseph's questions that have buttons, the tasks that wait for an answer or are labelled for your attention, exchanges of messages between two tasks that are paused, and the open pull requests of tasks that have finished. Each row has a short title, its project and how long it has waited. Click or tap a row to unfold it. A question shows Joseph's whole message with its buttons, and **Show in conversation**, which takes you to the message. A task shows what it asked, or what is wrong and what it said last, with **Open task**. With three rows or fewer the newest is already unfolded, and a row that arrives while you read stays folded. The heading shows how many rows there are, and a click or tap on it folds the group. When nothing waits the group is not there.

Answer a row with one of its buttons, or press **Reply** to answer in your own words. Reply takes you to the message box, as it does on one of Joseph's messages: the line above the box says what you are answering, and you can type at once, dictate or attach files. On a phone the list closes and the keyboard opens. Text you had in the box already stays there. The × on the line, or Escape, cancels the reply. An answer to a task's own question goes straight to the task and not into the conversation, and a line on the page says so. A task that waits at a prompt in its terminal can only be answered there, so its row has the link to the task. A paused exchange has **Let them carry on** and **End the exchange**.

Each thing in the list takes one answer, wherever you give it: with a button in the row, with a reply, on the message in the conversation, or on the task's page. A second button press is not sent, and the page shows the first. To change an answer you gave Joseph, press **Reply** on the message in the conversation, as often as you need: see below. Until your answer has been delivered the row stays with what you answered, under the others and outside the count. Then it leaves the list, in every open tab and on every device, and the conversation keeps the question with your answer. The rows below move up as it goes, so a tap within the next second could land on a question you did not mean. Such a tap is not sent, and a line on the page says so: tap again if you did mean it. The same holds when a row comes or goes because of something else, such as an answer on another device. An answer given with the keyboard is always sent. The server also takes a row off when Joseph withdraws the question or asks it again, when the task that waited for it carries on, and when that task is archived. In the conversation the buttons of a question that was answered with a reply, or withdrawn, are grey, with a line that says what happened. A task that waits for you to allow something has no row: its request is the card above the conversation, and it counts in the same number.

Sometimes the server cannot tell whether your answer arrived, for example because you cancelled it, or because the agent stopped as it was being typed in. The row then comes back with your words and says that they **may or may not have arrived**. Nothing is sent again by itself. Answer again, or press **It arrived**, which is there unless a task is still waiting for the answer. **Reply** puts the words you typed back in the message box if it is empty, so that you can change them or send them as they are. When the words are still held for the agent's terminal, the row has **Send again** and **Drop** instead.

Every message of Joseph's keeps its **Reply** button, also after you have tapped a choice, replied to it or left it until it closed. A further reply reaches Joseph with your first answer beside it. Joseph goes by the latest one where that can still be done, and tells you what can't be undone. The choice you tapped stays marked, and the question does not come back to the list. A further reply about a pull request is for the commit you were asked about, and never approves a newer one. If your last reply to the message said exactly the same, it is not sent twice.

If you are replying to a task's own question or to a pull request's row, and it is answered on another device while you type or changes (the task asks something else, or the pull request gets a new commit), your reply is not sent, and the page says why. The text and its files stay in the box and are still a reply. Cancel the reply to send it as a message of its own.

A question stays in the list after **Reset conversation**, with **Show in history** in place of the link to the conversation. Answer it as you would any other: the new Joseph is given the whole question and its choices together with your answer. A reply you had begun to such a question stays a reply to it through the reset. The list holds the questions asked since the update that brought it. An older message with buttons is still answered in the conversation.

Under the rows is one folded line, **Later**, with how many things wait there and when the next one comes back. It holds what does not need you yet, and none of it is in the count. Joseph puts something there when you say "later" to a question or ask to be reminded of something: "Remind me on Monday morning to renew the certificate", "Ask me again when the import task has finished", "Remind me to listen to the result when I have headphones". Unfold the line to see the rows, each with everything that brings it back. A row with a date, or one that waits for a task or a pull request, comes back by itself, and you get a notification. Nothing notifies you when Joseph puts something there. A row that waits for something only you can see has a **Now** button. You can answer a row while it is in Later, as you would any other. A row in Later never hides a task that waits for you, nor the open pull request of a task that has ended. The one exception is a question that you put off yourself: it keeps the place of the task's own question, or of the pull request whose address it has, until it comes back.

Later also holds the questions you need not answer, marked **optional** with the date they lapse and what Joseph will do then. Such a question lapses after seven days: Joseph goes on with what it named, the row goes, and the message in the conversation shows its buttons greyed out with the date. To answer it after that, send Joseph a message. A question without such a default stays until it is answered. Ask Joseph "what lapsed?" to hear what went that way in the last two weeks.

A pull request that a task opened on github.com has a row from the time the task ends, whether it finished, failed or was cancelled, until the pull request is merged or closed, wherever that is done. A pull request that several tasks worked on, such as one that opened it and one that fixed what a review found, is one row, named after the task that reported it last. The row has the task's name, the pull request's number and what its checks say (**checks passed**, **checks failed** or **no checks**), with a link to the pull request and **Open task**. The row also shows the commit those checks ran on. **Merge it** tells Joseph to merge that commit and no other, and **Have the checks fixed** is there when they failed. You can type something else, or merge it on GitHub. When the pull request gets another commit the row starts afresh, and an answer you gave about the earlier commit is not used for the new one. Until GitHub has said which commit it is at, the row has no button. A draft, and a pull request whose checks are still running, waits under Later and moves up when it is ready, with no notification. When Joseph has asked you about a pull request, and its message has the address, you see that question and no second row. The server asks GitHub every five minutes, so a merge shows within that time, and when GitHub cannot be reached the rows stay as they are. A pull request on another host than github.com has no row.

Joseph keeps the list short. It may have twelve questions of its own in it, and once a week the server reminds it of those that have waited for more than two weeks, so that it settles them, asks again or moves them to Later.

The list is grouped by status, each group newest first: **Queued** (waiting for a place to start), **Active** (starting or running), **Paused** (waiting for an answer, idle, or labelled for your attention as described below), **Finished** (completed, failed or cancelled) and **Archived**. A group with no tasks has no header. Click or tap anywhere on a group's header to close it, so that only the header and its task count stay, or to open it again; the chevron at its right end shows which. Every group starts open except Archived, which starts closed. Only the Active title is blue and the Paused title yellow, as the status chips are. What you opened or closed is in the address (`/?collapsed=paused+finished`, or `/?expanded=archived`), not saved on the server, so it is per device, survives a reload and works with the back button. A closed group's tasks are not read from the database.

Joseph can answer with an emoji in place of a message. When you ask for something simple and it has nothing to report, or you thank it, it may put a thumbs up or another emoji on your message, and that is its whole answer. When Joseph asks a question with a few fixed answers, such as yes or no, it can offer them as emoji buttons under its message. Press one and Joseph gets your answer and acts on it. You can choose once for each message: your choice is marked, the others are greyed, and it cannot be changed, so answer in words if you want to say something else. You can also ignore the buttons and type. Joseph may give each emoji a few words of its own, which are shown on the button beside it, so you can read them on a phone too; the buttons wrap onto more lines when there is not room for them on one.

**Previous** and **Next** under the list turn the page, and between them the list says which tasks it shows, such as `21 to 40 of 57`. The page is in the address (`/?page=2`), so a reload or the back button returns to it. The list keeps its order whatever is waiting. Instead, **Previous** and **Next** show what lies on the pages that way: a button turns yellow when a task on any page in its direction waits for you (it waits for an answer, is labelled for your attention, or is queued or starting), and blue when none does but one is running there. Yellow wins over blue, and an idle task with nothing outstanding and a finished one colour neither. The button also has a dot, which pulses for running tasks, and its label and tooltip say what is there, such as "Next page, older tasks, tasks waiting for you". A new task joins the first page at once; on a later page the list stays as you have it, and a line above it offers the new tasks.

The magnifying glass at the top of the list searches the tasks. Type part of a task's name, its repository, its branch or the name of its named workspace; each word you type has to be found in one of them, and case does not matter. The search covers every task, not only the page on show, and the colours of **Previous** and **Next** count only the tasks the search finds. Archived tasks are found too, in the Archived group, which stays closed until you open it. Status is not searched. The search is in the address (`/?search=report`), so a reload keeps it. The cross or Escape closes it and brings back the whole list.

On a phone, and on any screen narrower than 1024 pixels, the task list is in a panel that slides in from the right. The button with the list icon at the top of the page opens it, and it shows a number when something waits for you: the rows of **Needs you**, and any request for your decision. The cross, a tap outside the panel or Escape closes it. A request for your decision is shown above the conversation.

On a phone a short message is written beside the message box's buttons. When it no longer fits on one line there, the text takes the whole width of the box and the buttons stay where they are, in a row beneath it.

If something comes in while you are half way through a message, you can put the message aside. There is one button for this, at the right-hand end of the message box, and it changes with what the box holds. While the box has text, the button stashes it and clears the box; Ctrl+S (Cmd+S on a Mac) while typing does the same. While the box is empty and something is stashed, the button opens the list of stashed drafts, newest first, and choosing a draft takes it out of the list and puts it back in the box. In both cases the button shows how many drafts are stashed. With an empty box and nothing stashed there is no button. A box that holds only spaces or line breaks counts as empty. A draft is only put back into an empty box, so to get at the list while you are typing, stash what you have first. The bin beside a draft deletes it after a second press. Drafts are kept on the server, so they are the same on every device you are logged in on, and they stay when the conversation is reset. The box also remembers what you were typing if the page is reloaded, on that device only.

Tasks and messages are coloured by topic, so that you can see which belong together when several things are under way in one conversation (a topic is a broad area, such as Fitness or the website, that Joseph files each message under, and the button in the conversation's toolbar shows one topic at a time). A message from Joseph has its topic's colour down its right edge, with the names of its topics above its text, each beside a dot in its colour. Your own message has the colour down its left edge once it has a topic, which it usually takes from Joseph's answer. A message with several topics takes the colour of the first. Each task in the list has the colour of its first topic down its left edge, with its topics named under its name, and so have the header of the task's own page and a permission request from the task. A message or task with no topic, or only General, has a grey edge (your own messages have none). The topic picker has a dot in each topic's colour, and its button's tag takes the colour of the topic you are viewing. The colours change as soon as Joseph files a message, sorts older ones, or renames or merges a topic.

Click or tap a task in the list to see only what Joseph has said about it. The conversation then shows Joseph's messages about that task alone, with a bar at the top giving the task's name, with its topic's colour down the edge, a link to the task's page and **Show all**. Your own messages are left out while the filter is on, since nothing records which task each one was about, and so is an emoji Joseph put on one of them. Click the task again, or **Show all**, to go back to the whole conversation at its latest message. New messages about other things are not shown while the filter is on, and **Show all** counts them. You can still send Joseph a message; the filter stays on, and your message is counted with the others. The filter is in the page's address (`/?task=<id>`), so it survives a reload, works with the back button and can be bookmarked; an address naming a task that does not exist or is archived shows the whole conversation. On a phone, tapping a task closes the tasks panel. Each task has a separate button with a terminal icon on its right edge, **Open session**, that opens the task's page; the bar over a filtered conversation has one too. Under it, a task that has completed, failed or been cancelled has an **Archive task** button, which archives it at once and takes it out of the list. With the Archived group open, an archived task has **Unarchive task** in the same place, which puts it back as it ended: completed, failed or cancelled. Neither asks first, since each undoes the other, and a second tap within a second on the button that took the first one's place is ignored. The focus moves to that button, or to the next card when the task leaves the list, and a screen reader hears "Archived" or "Unarchived" with the task's name. An archived task's scratch area or worktree is kept for a while (see [Archived tasks](#archived-tasks)), and its card says until when, or that the files have been removed. Unarchiving within that time brings back everything as it was, workspace included, so `promote_workspace` works again. After it, unarchiving brings back the task and its log alone: the scratch area or worktree has gone (the branch is still there). The agent's own runtime files always go at archive. A message matches a task only if the server recorded which tasks it was about. Messages written before the server kept that show only in the whole conversation.

The page of the list, the closed and opened groups, the search and the filter by task are kept in the address together (`/?page=2&collapsed=paused&search=report&task=<id>`), and changing one keeps the others, except that closing or opening a group, or changing the search, goes back to the first page.

There are twelve colours. Each new topic in a conversation takes the colour fewest topics have, so the first twelve topics all differ; after that colours are shared. A topic keeps its colour for the rest of the conversation, through a rename, and is the same on every device. When two topics are merged, the merged messages take the colour of the topic they joined. A new conversation starts with no topics, so the colours start again. Joseph says which tasks each message is about. When it does not, the server takes the task whose report Joseph is answering and any tasks it has just started, which is sometimes wrong. Those tasks decide which messages a filter by task shows.

**Reset conversation**, above the conversation, ends Joseph's session and starts another, which starts without this one in its context. Use it when the conversation has grown long or gone astray. Tasks carry on and report to the new one. The old agent is stopped first: if the server cannot make sure it has gone, nothing new is started, the page says so, and you can try again. Cancelling a task works the same way: a task whose agent may still be running stays open.

Nothing is lost by a reset. What your tasks and schedules had reported and Joseph had not read yet goes to the new conversation. A message of yours that it had not read stays in the old one, so send it again if you still want it. The **History** overlay (the speech bubbles in the header, History in the menu on a phone, or `/?history=1`) opens over the page you are on and lists every conversation, newest first, with when it began and ended, how many messages it holds and its first line, and searches the messages of all of them, newest first, in any case (`strasse` finds `Straße`). The search matches the messages with their secrets masked, as Joseph's search does, so a word that is only inside a password or token is not found. A search reads the newest 50,000 events at most; when it stops there before it has found everything, it says so and offers to search each older conversation on its own. Choose one to read it as it was, pictures and reactions included, on a page of its own (`/history/<number>`), whose list button brings the overlay back. The new Joseph is told the number of the conversation before its own and when and how it ended, and it reads that conversation's last messages, or searches any earlier one, with its own tools, so you can say "go on with what we were doing" or ask about something from last week. Old conversations are never removed.

If an agent is stopped by a permission prompt, the request appears on the dashboard and on the task's page with **Allow** and **Deny**. The request says what the tool is asked to do, in rows with labels: a command in a code box with its description and timeout, an edit as the file and the lines removed and added, a fetch as a link, an MCP tool by its name and server with its arguments as fields. A command is shown whole, with its lines, blank lines and indentation as they are, under the directory it runs in when that is known. Copilot names only its session's directory, so the row is labelled that way. Each line of a longer one has its number, and an arrow (↪) marks a row that goes on from the row above. A long request scrolls inside its panel, and a line above the buttons says how much is still below. One of more than about 500 lines comes in parts, with buttons to step through them and the numbers of the lines you are looking at. The button in the panel's corner opens it full screen, with **Allow** and **Deny** at the bottom. Escape, the cross, a tap beside it or the phone's Back closes that view, and none of these answers the request. **Allow** and **Deny** are dimmed for half a second after a request opens, closes, comes or goes, and take no press until then. Characters that you would not see, or that change how the text reads, are marked and explained: control characters, marks that turn the direction of writing, long runs of spaces, and letters of another alphabet that look like Latin ones. A note tells you when the text has a marker where a secret may have been taken out, and when part of a command did not reach the server. For OpenCode it also tells you when the command or its directory was changed after the agent asked for it, or when what runs may differ from what is shown: the request then has both the command and what OpenCode checked, and you can still answer it there. A tool Joseph has no layout for still gets its arguments as labelled fields, and the task's log shows the request in the same way. The push notification shows nothing from the request, since it leaves the server and shows on a locked screen: only what kind of tool it is, in the server's words, as "It wants to run a shell command." A tool the server does not know, an MCP server's tool among them, is "a tool", and a Copilot prompt is "It is waiting at a permission prompt." Open the request to see the rest.

A task sometimes stops and waits without telling anyone, for example by writing a question in its terminal. The server reminds it once to use its tools. If it stops again, Joseph is told what the task wrote and puts the question to you or tells the task to carry on. Such a task is labelled **stopped, no report** in the task list, and its page shows what it wrote last. A task that has been running for ten minutes with nothing new in its log or its terminal is labelled **running, gone quiet**, and Joseph tells you about it: open its page and look at the terminal. A task whose turn ended in an error, such as an overloaded server, is labelled **stopped on an error**: Joseph hears of it at once, sends the task on if the error looks passing, and otherwise tells you what it says. One stopped by a usage limit is labelled **waiting for a reset** and carries on by itself, as [described below](#a-task-stopped-by-a-usage-limit). One that waits for something that is not a person, such as a backup that takes hours, is labelled **waiting**, and its card and page say what it waits for and by when it looks again. It needs nothing from you, so it is not in **Needs you** and does not count in the number on the tasks button. It carries on by itself, and the server has it look again when that time comes. If it has waited for a day in all, Joseph tells you so, and again for each further day. You can still send it a message through Joseph, which ends the wait. A task whose agent has put up a prompt in its own terminal that the dashboard cannot answer is labelled **waiting at a prompt**: Joseph tells you what the prompt asks, and you answer it in the terminal on the task's page. A task labelled **did a message arrive?** was sent a message at a moment when its terminal gave no answer, so nobody knows whether the agent has it. Its page shows the message with **Send again** and **Drop**, and only you can choose. Look in the terminal first, since the text may still be in the input box. Sending again repeats the message if it had arrived, and waits until the box is empty; the page says at once that it waits. Clear the box and don't press Enter there, or the message goes in twice. Dropping it takes nothing out of the terminal, so clear the box first or the text goes in with the next message. A message to Joseph has the same buttons on the dashboard. Later messages wait until you have chosen. A task labelled **cannot take a message** has kept a message, or its own start, waiting for two minutes; its page says why, and has a **Drop** button to give the message up so that later ones go on. All of these but the two that wait by themselves count in the number on the tasks button. When a reboot or the end of tmux interrupts a task in the middle of a turn, the task keeps its conversation and is left idle. Joseph tells you once, and it carries on when it gets a message.

On a phone the tasks button also has a dot that shows where the tasks that are not archived stand. It is amber while a task is queued or starting (when something needs you, the number of things that do takes its place, in the same colour), blue and pulsing while any task is running, and green once every task has completed or is idle. A task that failed or was cancelled counts as finished. With no tasks there is no dot. The button's name says the same in words for a screen reader, such as "Tasks, 2 running".

Workers cannot use Claude Code's own question dialog or its plan mode, since nobody is at their terminal to answer. They are launched without those tools and ask with a tool of their own, so a question from a task always reaches you through Joseph. A Codex worker still has Codex's own question tool, so its instructions say that nobody answers that tool and that it must ask with the server's. Codex's plan mode is only entered by a person at the terminal. A Copilot worker is started with `--no-ask-user`, which takes away Copilot's question form, and Copilot's plan mode is only entered by a person at the terminal too. An OpenCode worker is refused OpenCode's `question` tool.

### Permission requests for connectors

Your Claude account's connectors, and any other MCP server a task's agent has, can be set to ask before they change anything ([Connectors that ask first](configuration.md#connectors-that-ask-first)). A Claude Code task that wants to add a time entry, comment on a ticket or change anything else in such a connector then stops at a permission request, as above. It names the tool and the connector, as in "wants to use `create_entry` from Timesheet", and shows every argument the call would send as a labelled row. Reading, listing and searching go through without a request. A connector of the account that isn't on the list yet asks each time, even to read, under its own name.

Two notes can appear on such a request. One says that it isn't certain the tool belongs to the connector whose name it has: deny it unless you know where the server comes from. The other says that Claude Code's own rules ask, which happens when the task's folder has a rule of its own for the tool. It then comes after your first **Allow**, for the same call.

**Allow** lets that one call through and nothing more. The next call asks again, and there is no button to allow a tool from then on. When a task makes several calls together, five time entries for example, the requests come one at a time, each when the one before it is answered, and each shows its own entry. **Deny** sends nothing, and the task is told that you refused. A request you leave for a day, or whose task ends first, is refused in the same way and the task is told that nobody answered. So is a call made while the server is restarting, and one from a subagent the task left running in the background, if the task's own turn ends before you answer.

The server also looks at each call once it is made. If one was not sent as you allowed it, Joseph tells you at once, and you can check the connector yourself.

Because the request is the confirmation, a task has no need to ask in words first. If your instructions to tasks tell them to ask before they change something in a connector that is listed, you can take that out for the listed ones. Do it once you have checked the names in the list ([Connectors that ask first](configuration.md#connectors-that-ask-first) says how), and once every Claude Code task that was started before the connector was listed has ended or been resumed. Keep the instruction for everything else: tasks in the other harnesses, and agents that run somewhere else with your account, are not asked this way.

### Harness, model and effort

Every session runs in a harness, with a model and an effort level. The harnesses are Claude Code (`claude-code`) and, where they are installed, OpenAI's Codex CLI (`codex`), GitHub Copilot CLI (`copilot`) and OpenCode (`opencode`). Sessions in them run side by side, Joseph can run in any of them, and Joseph in one harness starts tasks in another just as well. The top of a task's page and the header above the conversation, for Joseph itself, show all three as the table below describes. You can also ask Joseph what a task is running with.

A task in the list has less room, so its card shows a short label such as `claude-code · opus 5.5 · medium`: the harness, then the model and the effort the harness reports, or what the task was launched with until it has reported. A full model name is cut to its family and version, so `claude-opus-5-5` is `opus 5.5`. A choice left to the harness that it has not reported yet is left out. Hold the pointer over the label for the full one.

| Shown | Meaning |
| --- | --- |
| `model opus` | The session was launched with that model. |
| `default model` | The choice was left to the harness, and the harness has not yet said what it chose. |
| `model claude-opus-5-5 (default)` | The choice was left to the harness, which reports this one. |
| `model opus (claude-opus-5-5 in use)` | Launched with `opus`; the harness reports the full name. |

Effort reads the same way. The server reads both from the transcript the harness keeps: Claude Code writes each reply with the model and the effort it was made with, Codex writes each turn's model and effort in its rollout, and Copilot writes each change of model and effort, and the model of each reply, in its session log. For OpenCode, the server's plugin in each session reports the model and variant of each turn as it starts and ends; a model run with no variant has no effort to show. When a Codex turn names no effort, the page shows the model's default effort from Codex's catalogue. It looks every few seconds while a turn runs, so a session shows `default` only until its agent's first reply. If you change the model or the effort in a session's terminal, the page follows about half a minute after the next reply. When the server starts, it also fills in sessions that closed without these recorded, for as long as the harness still has their transcripts.

To choose for one piece of work, say so in the conversation: "run this one on opus at high effort". Joseph passes that to `start_task`. Claude Code takes the models `fable`, `opus`, `sonnet` and `haiku`, or a full model name beginning `claude-`, and the effort levels `low`, `medium`, `high`, `xhigh` and `max`. Codex takes the models its own catalogue lists for the account it is logged in with (Codex keeps the catalogue in `~/.codex/models_cache.json`), or the ones set in `codex.models`, or a full model name beginning `gpt-` or `codex-`, and the effort levels those models take. Copilot takes the models it lists for the account it is signed in with (or the ones set in `copilot.models`) and the effort levels those models take; it has no short names, and since Copilot carries on with its own default when given a model it does not know, a name not on its list is always refused. OpenCode takes a model named `provider/model` exactly as OpenCode names it, such as `anthropic/claude-sonnet-5` or `github-copilot/claude-haiku-5.5`, from the providers it is signed in to (or the ones set in `opencode.models`), and the effort levels are that model's variants, such as `low` or `high`. `opencode models` on the server lists the names. A name OpenCode does not list is refused, and an effort level given without a model is ignored, since OpenCode takes a variant only with its model. Anything else is refused before a session is made, and Joseph tells you what the choices are. The server does not know which effort levels each model supports. Where a model lacks the level asked for, Claude Code picks its own, and the page shows both.

A session keeps what it was launched with. When work for a branch would go to the session already on it and you have asked for a different model or effort, nothing is started: Joseph tells you what that session is running with and asks what you want. You can send the work to that session as it is, or cancel or finish it first.

The defaults, for tasks and for Joseph, are chosen under **Settings** or in `AGENTS.md`, as the next section describes. For rules that always apply, see [Delegation policy: AGENTS.md](configuration.md#delegation-policy-agentsmd).

### Defaults for harness, model and effort

**Settings** has a section with two groups: **Joseph**, for the agent you talk to, and **Session agents**, for the agents it starts for tasks. Each has a model and an effort level, chosen from what the harness takes, and, when there is more than one harness, a **Harness**. The section is called **Harness, model and effort** then, and **Model and effort** when there is only one. For Claude Code, **Another model** takes a full model name beginning `claude-`, and for Codex one beginning `gpt-` or `codex-`. Copilot and OpenCode take only the models they list. A name the harness does not take is refused, with the choices.

Each harness keeps its own model and effort. Choose a harness in the list and the page shows what was saved for that one; **Save** saves the harness and its model and effort together. A task Joseph starts in a harness other than the default one gets the model and effort saved here for that harness, so you can set, for example, opus for Claude Code and a GPT model for Codex, and switch between them.

What you choose is kept in the database and comes before `AGENTS.md`. **Default** means what `AGENTS.md` says (`coordinator.model` and `coordinator.effort`, `delegation.default_model` and `default_effort`), or the harness's own choice where it says nothing; the entry tells you which. The model and effort in `AGENTS.md` belong to the harness `AGENTS.md` names, so they never apply to another one. The harness marked **from AGENTS.md** is the one it names, and choosing it follows `AGENTS.md` if that changes later. The `coordinator` in those keys, and in a few other names in the configuration, is Joseph: the keys keep the word the agent was first called by. **Back to the defaults** clears the harness chosen for a group and the model and effort chosen for the harness shown.

- Session agents: the next task started without a model or effort of its own uses the new values. Tasks already running are not changed. A task you ask Joseph to run on a particular model or effort still gets that, and so does one that a rule in `AGENTS.md` covers.
- Joseph: a conversation keeps what it was started with, so a change applies from the next one. **Reset conversation** on the front page starts it.

If a harness no longer takes a saved value, because its models changed, the value is passed over and the page says so. A saved harness that is no longer installed is passed over too, and the one in `AGENTS.md` applies.

The page sets defaults. Two things come before them for a task:

- What you ask for in the conversation: "run this one on opus at high effort". Joseph passes that model and effort to `start_task` for that task alone.
- A rule in the text of `AGENTS.md`, below the front matter. Joseph reads the text when a conversation starts and passes the model and effort a rule names when it starts work of that kind. For example:

  ```markdown
  # Which harness, model and effort

  - Use haiku at low effort for documentation.
  - Use opus at high effort for coding.
  ```

A rule is plain language, so it holds as far as Joseph can tell which kind of work a request is. The order for a task is: what you ask for in a message, a rule in `AGENTS.md`, the choice on this page, `default_model` and `default_effort` in the front matter of `AGENTS.md`, then the harness's own choice. The first two reach the server as what Joseph passes to `start_task`. For Joseph's own session the order is the choice on this page, `coordinator.model` and `coordinator.effort` in `AGENTS.md`, then the harness's own choice. See [Delegation policy: AGENTS.md](configuration.md#delegation-policy-agentsmd) for more on rules.

### Progress of tasks

A worker writes progress notes as it goes. The latest one of an open task is on its card on the front page and at the top of its page, and a note the worker marked as important has a flag there and in the task's log. A task that has been working for 15 minutes with no note shows "No progress note for 15 min" instead, counting up. At that point the server also reminds the worker, once, to write one. If another 15 minutes pass with nothing, Joseph is told, looks at what the task is doing and gives you a line. A task that has gone quiet altogether is reported as stalled instead, never as both.

**Settings** has a **Progress of tasks** section with three choices:

- **Off**: Joseph is told nothing of progress. You still hear when a task ends or needs you, and the card still shows the notes.
- **Important only**, the default: Joseph passes on notes a task marks as important, such as a change of plan, and tells you when a task has worked a long time with no note.
- **Everything**: as important only, and Joseph also gets the routine notes, at most a batch every five minutes for each task, and gives you a line when they say something new.

A change applies at once, to tasks already running too. To treat one task differently, say so when you ask for it ("keep me posted on every step of this one", or "don't tell me about this one until it's done"); Joseph passes `progress` to `start_task` for that task alone. Schedules do not take this yet.

The waits are set in the server's configuration, in milliseconds or `nil` to turn a step off: `config :joseph, :progress_reminder_after` (15 minutes, for the line and the reminder), `:no_progress_report_after` (15 minutes after the reminder), `:no_progress_report_every` (at most one report an hour for a task) and `:progress_batch_every` (5 minutes, for **Everything**).

### Tasks in the sandbox

Where the server has a sandbox for tasks, each task's card and page carry a mark: **In the sandbox**, or **Outside the sandbox** with the policy's setting that decided, such as `sandbox.default=off`. A task that must be sandboxed says **Sandbox required** until its agent has started inside. A sandboxed task works in its own folders and cannot read the rest of your files. On a repository it has a repository of its own, and the server pushes its branch and fetches for it. It has a limit on the memory it may hold, and a task that fails because of it says so, with the limit. [Running tasks in a sandbox](setup.md#running-tasks-in-a-sandbox) has what it sees and how to choose which tasks run in it. A server with no sandbox shows no mark.

#### Repositories the server kept

When a sandboxed task is archived and its days are over, the server deletes the task's repository only if it knows that nothing in it would be lost. Otherwise it keeps it: the task's card shows it as not removed yet, and the reason is on the task's page. The usual ones are files that were not committed, a stash, commits left behind by an amend or a rebase, and files that were staged and then changed before the commit.

To remove one yourself, open the workspaces overlay, open the repository's worktrees and choose **Remove…** on the row of the archived task. The server looks again and lists all that would be lost for good, by name, and where the commits on the task's branch stay. If it could not read all of the repository, it also lists what it does not know, and you have to choose **Go on without knowing** before you can remove it. **Remove for good** deletes the repository, and **Keep it** changes nothing. While a repository is being removed, wait for it to finish before you remove another: what came of it is shown at the top of the overlay, also if you closed the overlay meanwhile. If the deletion fails part of the way through, it says that the removal was only partly done, and why. If anything in the repository has changed since the list was made, nothing is removed and you see the new list, which can read the same. Files that a `.gitignore` names, such as build output or a local settings file, always go with it. [What is kept](setup.md#running-tasks-in-a-sandbox) has the whole rule, and how to drop the commits the server holds on to.

### Archived tasks

Archiving a task stops its agent and removes the agent's own runtime files at once, but keeps the task's scratch area or worktree, or the empty directory a task with no workspace started in, for 7 days. Unarchive it within that time and everything is back as it was. After it, a sweep that runs every hour removes them. **Settings** has an **Archived tasks** section where you set the number of days, a whole number from 0 to 365; 0 removes the files when the task is archived, as before. A change applies from the next sweep, to tasks archived earlier too. In the **Archived** group, an archived task's card says until when its files are kept (adding "unless disk space runs low" while the early removal below is on), or that they have been removed. A workspace that another task still uses is kept until that task has gone the same way, and the card says so. So is a worktree with work that is not committed, which the card shows as not removed yet; each sweep tries again until the files are gone. A scratch area or worktree whose folder something else removed, such as an agent that took its branch, is marked removed at the next sweep, and at the first one after the server starts, and the card then says so. A named workspace, a repository's own checkout (where the direct lane works) and the files a task put out for you are never removed by this.

When the disk that holds the workspaces, or the one that holds the scratch areas, has less than 10% free, the sweep removes before their time the files of archived tasks that are on that disk, oldest archive first, until it has 10% free again. So the days set in **Settings** are the most a task's files are kept, not a promise. The disk is measured again just before anything goes, and a task whose files could not all go early (a worktree with work that is not committed, say) keeps them until its own time unless the disk is short of space again then. When the clean-up cannot be sure that it may delete, because another archive, unarchive or removal is busy with the task or `df` does not answer, it keeps the files and tries again at the next sweep. Archiving or unarchiving a task while its files are being removed waits for the removal to finish. `config :joseph, :archive, low_disk_percent:` changes the figure, and `nil` turns this off. `config :joseph, :archive, keep_days:` sets the days used when none have been chosen in **Settings**.

A task that completed or was cancelled is archived by the server itself once it has been finished for 14 days, so the Finished group does not grow for ever. The same **Archived tasks** section has the number of days, from 0 to 365, and 0 archives nothing by itself. The days count from the task's end, or from the last time you unarchived it. This archive is the same as one you make: it starts the days above for the task's worktree, which is then removed while its branch stays, and unarchiving within those days brings everything back. Nothing is said about it in the conversation. A task stays in the list, whatever its age, when:

- it failed, or is marked as needing a look;
- a question of Joseph's about it is still in **Needs you**, since archiving the task would take the question off unanswered;
- its worktree, or the checkout of the direct lane, has work that is not committed or not pushed;
- it has a pull request that is still open, or whose state the server cannot find out with `gh`;
- its scratch area is still there, which the policy's `workspaces.scratch_ttl` removes a week after the task's end unless you set it otherwise;
- an artefact it named has not been copied yet.

The server looks at 25 finished tasks an hour, oldest first, so a long list of old tasks is archived over some hours. `config :joseph, :archive, after_days:` sets the days used when none have been chosen in **Settings**, and `auto_batch:` the number of tasks looked at each hour.

### Files from a task

A task can put files out for you to open: a screenshot, a report, a web page. Joseph shows them in the conversation: a picture appears in place and opens full screen over the conversation when you click or tap it (close it with the cross, Escape or a tap on the dark part; **Open original** there opens the file itself), a link to a picture opens it the same way, a link to a Markdown document (`.md` or `.markdown`) opens it in the document viewer, another page or document is a link that opens in a new tab, and any other file is a download button. The document viewer shows the document over the page in the app's light or dark theme, following the device as it changes, and fills the screen on a phone. Its bar has the title (the document's first heading, or its file name), **Raw**, which opens the file as it is in a new tab, a download button and the close button; Escape, the cross, a click beside it on a wide screen and a phone's back gesture close it. In the Android app, Back closes the picture or document on show (the picture first, when one is open over a document) before it goes back a page. A link in the document to another document in the same task's files opens that one in its place, a link to one of its headings goes there, a picture in it opens in the image viewer, and a link to anywhere else opens in a new tab. A document over a megabyte (`config :joseph, :documents, max_bytes:`) is not rendered, nor is one whose page would be over four megabytes (`max_html_bytes`), as a short document that uses one reference link thousands of times can be, or that takes more than five seconds to render (`render_timeout`, in milliseconds); the viewer says so and offers the file as it is. When a message has several pictures or links to pictures, the arrows at the sides and the left and right arrow keys step through them. Ctrl, Cmd or Shift with a click, or the middle button, opens a picture in a new tab. They are also listed under **Files** on the task's page, where a Markdown document opens in the document viewer too. Each has an address of the form `https://<your address>/files/<task id>/<file name>`, which the agent prints in its terminal too. Only logged-in browsers can open them.

The agent has a folder for this, apart from the folder it works in, so nothing is put out by accident. A page among the files is shown sandboxed: its scripts run, but it cannot use your login or reach the rest of the app. Links inside the folder are not served, and nor is a file that has more than one name (a hard link). The files stay after the task is archived, so the conversation can go on showing them; the bin beside **Files** on the task's page deletes them. A video among them can be moved about in as it plays.

### Dictation

With dictation turned on, the message box on the dashboard and on a task's page has a microphone beside the paperclip. Tap it, speak and tap again, or hold it while you speak and let go. On a phone a panel above the box shows while it records, says which of the two will stop it, and stops it when tapped. The words go into the box where the caret was, for you to read and send; nothing is sent by itself. While you speak, a row above the box shows what a small, quick model hears, in faint ink, until the final text takes its place. Escape throws a dictation away. If the connection drops for a moment while you speak or before the text comes, the recording is sent again when the connection is back; if it stays away for twenty seconds, or the server does not answer within ten seconds of your stopping, the dictation ends, the page says so, and you dictate again. A key can be held to dictate too, once you choose one for the device under "Push-to-talk on this device" in the settings; Right Option on a Mac, Right Control on other computers and Volume down in the Android app are suggested (see [Push-to-talk from a key or a button](dictation.md#push-to-talk-from-a-key-or-a-button)). The audio is turned into text on the server and is never kept. Misheard names are then put right, and a strip of chips above the box shows each change: press one to put the words back. Dictation learns from that, and from words you retype.

In the Android app, holding the phone's power button can start a dictation in the conversation and send it, once Joseph is chosen as the phone's digital assistant: see [Joseph as the phone's assistant](android.md#joseph-as-the-phones-assistant). With the phone locked and quick answers turned on, a short request that needs nothing of yours, such as the time, a sum, the weather or a question of general knowledge, is answered on the lock screen by the server, without an unlock. Joseph has no hand in such an answer, and neither the question nor the answer is in the conversation; **Ask Joseph** on that screen unlocks and sends the question. See [Quick answers at the lock screen](dictation.md#quick-answers-at-the-lock-screen).

It is off until `services.joseph.dictation.enable = true;` is set (without the module, until `JOSEPH_WHISPER_URL` is), and it needs a GPU to be quick. [Dictation](dictation.md) has how it works, the options, the hardware it needs and what to do without a GPU. Words it should know go in `dictation/glossary.md` in the vault, one list item each; what it learns is in `learned.md` and `rejected.md` beside it.

### Reading replies aloud

Each device can have Joseph's replies read aloud: turn on **Read replies aloud on this device** in the settings. It is off until you do, and the choice is kept by that browser or app alone. **Hear the voice** plays a sentence, and the line under it says which voice reads.

The voice is made on the server, so it is the same on every device and the words go nowhere else. It is there when `services.joseph.speech.enable` is set (see [Reading aloud](setup.md#reading-aloud)). If more than one voice is installed, the settings have **Joseph's voice**, which chooses the one that reads on all your devices.

While it is on, each new reply from Joseph is read when it arrives in the conversation on the dashboard. Replies already there when the page opened, and those shown again when you change topic or load earlier ones, are not read. Code blocks, pictures and web addresses are left out (bare ones such as `example.com/reset?token=…` too), and so are commit hashes; a link is read by its words. In place of an API key, a login token, a password written after its name (`DB_PASSWORD=…`) or anything else that looks like one, the voice says "a key, not read out". Changing topic or task stops what is being read. A **Stop reading** button shows above the message box while it reads, and Escape stops it too. Starting a dictation stops it, and so does asking a question with the power button of an Android phone. The reply that was stopped stays stopped and is not taken up again after the answer, but a reply that arrives while you speak is read once you have finished. If the conversation is open in several tabs of one browser, one of them reads each reply.

When the server cannot make the speech, or has no voice set up, nothing is read and a line above the message box says why. A reply with a passage that would take minutes to say, such as a long run of digits or a script the voice can only spell out, is read as far as that passage. You can let the device's own voice step in there with **Use this device's own voice when the server's cannot be used**, a setting of each device that is off by default. That voice may send the words to the company that makes it, such as Google. On the phone it is the engine and voice chosen in Android's settings (**Settings**, **System**, **Languages**, **Text-to-speech output**); a browser uses one for the page's language, on the device where there is one.

The Android app plays the server's voice from version 0.6.0, and an older app says that it needs an update. It reads at the phone's media volume, which the volume buttons change while the app is open or reading. It goes on when you switch to another app, and a silent notification with a **Stop reading** button shows while it lasts; swiping Joseph away from the recent apps stops it too. The reading stops when the screen goes off, as when you lock the phone, when headphones are taken out or lose their connection, and when a call comes in or another app starts to play. Other apps cannot record it. The screen does not time out [while a reply is read](#keeping-the-screen-on). While the phone is locked it reads nothing, except the reply to words you have just sent with the power button, which it reads even if you lock the phone, and a quick answer on the lock screen, which stops when the screen goes off. After such words the notification says that it is waiting for the reply, for two minutes at most. **Stop reading** in the notification or on the page, turning reading aloud off and taking the headphones out end that wait too. It never shows what a reply says. A reply that comes while you are in another app may not be read on Android 17 unless the phone is connected under **This phone**, because Android then keeps the app from starting to play.

A browser plays sound only after you have touched the page, so the first reply after opening it may wait for a tap or a key. A line above the message box says so.

### Attaching files

You can attach files to a message, on the dashboard and in the message box of a task's page. Press the paperclip beside the box to choose them; on a phone that offers the photo library, the camera and your files. You can also drop files on the conversation (on a task's page, on the terminal or the message box), or paste them into the box: a screenshot on the clipboard is attached, and so are files copied in a file manager. Pasting text still pastes text.

Each file starts to upload at once and appears above the box with its name, its size and its progress. The cross beside it takes it off again. A message can be files with no text. It is not sent while a file is still uploading, and a file that was refused has to be taken off first. In the conversation your message shows its pictures small, and a click or tap opens one full screen; any other file is a button that downloads it.

If the server is too slow to say whether it has your message, the message stays in the box and a line above it says so. Send it again unchanged: it is delivered once, with its files. The files are listed in the box meanwhile, and a different message is not sent while they wait. To send one, take the files off the box first.

Joseph cannot open a file itself. It gets the name, type, size and place of each one, and passes the files to the task that does the work, which opens them from the server's disk. On a task's page the files go straight to that task, and the task's log shows the message as the task received it, with the list of files the server added at its end. If Joseph answers a message of files with an emoji, its log quotes your text, or the files' names when there was no text.

A message takes 10 files of up to 25 MB each, of any type. Three environment variables change that (set them through `environment` in the NixOS module):

| Variable | Default | Meaning |
| --- | --- | --- |
| `JOSEPH_UPLOAD_MAX_MB` | `25` | The most megabytes in one file. |
| `JOSEPH_UPLOAD_MAX_FILES` | `10` | The most files in one message. |
| `JOSEPH_UPLOAD_TYPES` | any type | The extensions that are taken, separated by commas, such as `.png,.jpg,.pdf`. |

The server checks all three, whatever the browser says.

The files are kept in `paths.uploads` (`JOSEPH_UPLOADS_DIR`), each in a folder named after a random id, under a name the server makes from the one the file came with. They can be read by the account the server runs as and by nobody else, and are never executable. A file that is still uploading, or waiting for you to press send, is held the same way in `.staging` inside that directory, and never in `/tmp`. Only logged-in browsers can open `/uploads/...`. A PNG, JPEG, GIF, WebP or AVIF picture is shown as it is, and every other file, an HTML page or an SVG included, is only ever handed over as a download, so nothing you attach can run as a page of the app.

Attachments are kept until you delete them, so the conversation can go on showing them. To clear them, delete the folders under `paths.uploads`, all of them or the older ones, and leave `.staging` alone:

```sh
find /var/lib/joseph/uploads -mindepth 1 -maxdepth 1 -type d ! -name .staging -mtime +90 -exec rm -r {} +
```

A message whose file has gone shows it as deleted, and Joseph is told so if it tries to pass the file on. The uploads are not in the vault, so whatever backs up the vault does not back them up; see [Restoring a server](setup.md#restoring-a-server).

A proxy in front of the app needs no larger request size for this. Uploads travel over the app's WebSocket in pieces of 64 kB, which a limit on request bodies such as nginx's `client_max_body_size` does not count. The proxy does have to pass WebSockets, as it does for the rest of the app. If a browser has fallen back to long polling, each piece is sent as about 90 kB of a request, and the pieces of files that upload at the same moment can share one request: with the default of 10 files that stays under the 1 MB nginx allows by default. If you raise `JOSEPH_UPLOAD_MAX_FILES` above 12, raise `client_max_body_size` as well, by 90 kB for each file.

Stashing a draft stashes its text only. Files waiting above the box stay there, and are lost if you close the page before sending.

### Artefacts

When a task completes it names what it produced. A file or folder among those, in the directory the task worked in or in its files folder, is copied into the vault under `artefacts/<date>/<task name and ID>/`, so it is still there after the task's scratch area has been removed. A web address is recorded as a link, and anything else as a note. Nothing is copied from outside the task's own directories, and links between files are not followed.

Joseph can list what is in the store and tell a later task where to find it. The store has no page in the web app yet: open the files in the vault, or ask for one to be put in a task's files folder.

### Memory

Joseph remembers things across conversations: your preferences and corrections, facts about you and your projects, and lessons from how earlier conversations went. It saves, changes and deletes these on its own judgement and tells you in a line each time ("Saved to memory: …"). Ask it what it remembers, or tell it to forget something. A new conversation (**Reset conversation**) keeps the memory, and so does a change of Joseph's harness.

Each memory is a Markdown file in the vault: Joseph's own in `coordinator/`, and what it has learnt about a repository in `repos/<name>/`. Each folder has an index, `MEMORY.md`, which goes into the instructions at launch. A repository's memory is given to every task on that repository, whatever its harness, and tasks can read it but not change it. A task can suggest something for it when it finishes, and Joseph decides whether to keep it. Passwords, tokens and keys are refused.

The light bulb in the header (Memory in the menu on a phone, or `/?memory=1`) opens an overlay that lists what Joseph has kept, by type, for itself or for one repository. Choose a memory to read it in the overlay, then **Edit** to change the whole file or **Delete** to remove it and its line in the index. Back, Esc or the arrow beside the title goes back to the list. If you leave an edit without saving, what you typed comes back the next time you edit that memory. The overlay follows changes Joseph makes while it is open. You can also edit the files in the vault directly. Joseph reads them as they are whenever it looks, and the index in its instructions is read again the next time it starts. **Settings** has a switch that turns memory off: Joseph and tasks then neither see nor change it, and the files stay where they are.

Claude Code has an auto memory of its own. While Joseph's memory is on, Joseph's own agent is started with it turned off, so that Joseph has one memory and it is the server's. Workers keep Claude Code's memory as usual, beside the repository's memory from Joseph. Codex's memory feature is off for Joseph's agent. Copilot's memory cannot be turned off for one session; Joseph on Copilot has no tool to write to it, but Copilot may still add what it recalls to Joseph's messages.

### Widgets

Ask Joseph for a widget and it builds one: a small card for something you want to keep an eye on, such as today's calories against a target, whether a build is passing, or the days to a holiday. The squares icon in the header opens the widgets over whatever page you are on, and carries a dot while a widget has changed since you last looked. The dot is cleared on every device when you open the widgets on any of them. `?widgets=1` in the address opens them.

A schedule can keep a widget fresh: ask for "a widget with my calories today, updated every half hour from the food log", and Joseph makes the widget and a schedule whose task reads the log. Tasks cannot write widgets. They send the figures to Joseph as widget requests, which the server checks and keeps, and Joseph applies them without the figures passing through its conversation. It applies routine figures quietly and tells you when it makes, changes, deletes or restores a widget, or turns a request down. When a schedule is set up to feed a widget, Joseph names it as the widget's feeder, and that schedule's figures go straight into the widget without waiting for Joseph; the card then says it was updated by the schedule. Anything else the schedule asks for, such as deleting the widget or changing its layout, still goes through Joseph. A card whose figures are older than the widget expects fades and says Stale.

The Arrange button at the top of the widgets puts them in order: move a card up or down (or drag it by its grip on a desktop), make it Wide to take both columns on a wide screen, hide it, or delete it, which asks first. Changes are saved at once. Hidden and deleted widgets are listed at the end, where Show and Restore bring them back. When you delete a widget Joseph is told, so that it can offer to stop whatever keeps it up to date; hiding one tells it nothing. You can also ask Joseph to arrange them for you. The speech-bubble button on each card puts a line about that widget in the message box, ready for your question.

Widgets are files in the vault's `widgets/` folder, one folder each, which you can read and edit; your arrangement is `widgets/layout.json`. A widget that is deleted moves to `widgets/.deleted/` and can be brought back; the latest 20 deleted copies are kept (`max_deleted` in `config :joseph, :widgets`), and they do not count towards the limit for all widgets. A widget can hold series of figures over time, such as your weight each day, and draw them as a chart or a small sparkline: ask for "my weight over 90 days against a target of 78 kg by March". A figure can be drawn as a ring or a gauge as well as a bar, and a chart as lines, bars or filled areas, stacked if you like. A series of entries, such as each meal as you log it, can be drawn as daily (or hourly, or weekly) totals, counted in the widget's time zone. A widget can show a picture too, such as a rain radar map or a chart a task drew: the task puts the image in its files area, and it is copied into the widget, so the card never loads anything from another site. Pictures can be PNG, JPEG, WebP or GIF, up to 2 MB and 4,096 pixels a side, ten to a widget; SVG is refused. When a widget's data is older than it should be, Joseph is told once and looks into why. Each series is a CSV file in the widget's folder, one point to a line. You can add points to it by hand in the format its lines already have. A line written another way, such as with a plain date, or a file you make yourself for a series that has no points yet, can be lost at the next write, so ask Joseph to start a new series. Widgets have limits: 100 of them, 1 MB for a series, 8 MB for a widget and 200 MB for them all. Raise them with `JOSEPH_WIDGETS_MAX_COUNT`, `JOSEPH_WIDGETS_MAX_SERIES_MB`, `JOSEPH_WIDGETS_MAX_WIDGET_MB` and `JOSEPH_WIDGETS_MAX_TOTAL_MB` (in `services.joseph.environment` on NixOS), or with `config :joseph, :widgets` in a checkout, which also takes `max_spec_bytes`, `max_data_bytes`, `max_notes_bytes`, `max_nodes`, `max_depth`, `max_images`, `max_image_bytes` and `max_image_side`. A change that would pass a limit is refused, never trimmed, and Joseph tells you. A series of one point a day takes about 30 KB a year.

### Tasks that message each other

Two tasks can talk to each other directly once Joseph has linked them: a reviewer and the author of a pull request, say, or a research task that hands its findings to the task writing the code. Joseph links tasks when the work calls for it, and you can ask: "Start a review of the PR and let the reviewer talk to the author." It gives each link a purpose, such as "review of PR 240", and each task is told who its peer is, where it works and what the link is for. Without a link, tasks cannot reach each other at all.

The tasks then go back and forth without Joseph, and so without you. Joseph hears when a task finishes, with how many messages it sent and received, and when something needs a decision. A task waiting for its peer's answer says on its page that it is waiting for a reply from a peer and does not count among the tasks that need you. If the answer has not come within 30 minutes, Joseph is told, and the task then counts among those that need a look.

On a task's page, a message from a peer is titled with the peer's name, linked to its page, and so is a message the task sent. The **Peers** section lists the task's links, what each is for and its chains of messages, each with how many hops it has had.

Limits catch two tasks that go round in circles or run on too long. When one is reached, the chain of messages is paused, no message is lost, and Joseph decides whether it goes on. It asks you first when the tasks seem to be in a loop, such as both sending the same words again and again, and it may ask you in other cases. Say "let them carry on" or "stop that exchange". While a chain is paused, every new message between those two tasks waits too. A paused chain shows in the warning colour in the **Peers** section, and both tasks count among those that need a look. The limits and whether Joseph may link tasks on two different repositories are in `AGENTS.md` ([Delegation policy](configuration.md#delegation-policy-agentsmd)).

A task treats a peer's message as information, never as an order. Before it pushes, merges, deletes, spends money, runs a command a message gave it or does anything else that cannot easily be undone, it asks, and the question comes to you through Joseph. Messages are checked for secrets, which are replaced before the peer sees them, as in a task's log.

### What a task did

Joseph can read a task's own log: the messages the task was given, what it wrote in its terminal, the commands and other tools it ran and what they answered, each with its time. It can also read what the task's terminal shows at the moment, which is where a permission prompt or a question shows. So when a task sits idle without a report, runs for a long time with nothing new, or reports something that does not add up, ask Joseph what the task is doing or what happened. It looks before it answers, and before it cancels a task that seems stuck.

The log is the transcript the harness keeps. For Claude Code that is a file under `~/.claude/projects/`, or under `projects` in `CLAUDE_CONFIG_DIR` when that is set for the server, and the server finds it by the session's ID. For Codex it is the rollout under `~/.codex/sessions/`, or `sessions` in `CODEX_HOME`, found by the ID Codex gave the session. For Copilot it is `events.jsonl` in `~/.copilot/session-state/<session ID>/`, or under `session-state` in `COPILOT_HOME`. For OpenCode it is the session in OpenCode's own database, which the server reads with `opencode session export`. Codex calls tools, the joseph tools included, from small scripts it runs with its `exec` tool, so a Codex log shows those scripts and what they printed. It is still there after the task has ended and after it is archived, until the harness clears its old transcripts. The screen is only there while the task is alive.

Joseph gets a page of the log at a time, the latest entries first, with long entries shortened. A log holds command output, file contents and text from the web, so Joseph is told to treat it as a record and never as instructions. Secrets are replaced with `[redacted]` before Joseph sees them, by the gitleaks rules (vendored in `priv/secrets/`; `dev/secrets/update.sh` updates them) and a few of the server's own: tokens of known providers by their shape (GitHub, GitLab, AWS, Anthropic, OpenAI, Slack, Stripe, Google, JSON Web Tokens and about two hundred more), private keys, high-entropy values given to names such as `api_key`, and, whatever their entropy, values given to a name ending in `password`, `passphrase`, `secret`, `token`, `credentials` or a kind of key, or in capitals ending in `KEY`, or to `pw`, `pwd`, `PASS` or `DB_PASS`, in prose, shell, YAML, JSON or a Markdown table, with Markdown round the name or a no-break space or full-width colon by it; the credentials in an `Authorization` header, all of it when the scheme is not a known one, and after `Bearer` or `Basic`; cookies; Claude Code's OAuth tokens and Tailscale keys; the password in an address, or a token as its user; secrets in an address's query (`?sig=`, `?key=`); and the password in `mysql -pX` or `sshpass -p X`. A token is found whatever follows it: a full stop, a bracket or the rest of an address. Where it cannot tell where such a value ends, more is replaced: after `password:` the rest of the line goes, and a quote that never closes takes the rest of the text. A text over 1 MB, or one that cannot be scanned within its time limit, is withheld whole. A secret under any other name, printed with nothing to mark it, or encoded, is not caught. The transcript file itself is not changed.

The task's page in the web app does not show this log. It shows the terminal and the events the server recorded.

### Plan usage

The chart icon in the header opens the **Usage** panel over whatever page you are on. On a wide screen it hangs under the icon; on a phone it comes up from the bottom as a sheet. The icon, Esc, a click or tap outside the panel and its close button all close it, and the focus goes back to the icon. While it is open it follows new figures as they arrive. The address `/usage` opens it over the dashboard.

The panel shows how much of each plan's allowance is used: the Claude subscription behind Claude Code, the ChatGPT plan behind Codex and the GitHub Copilot plan behind Copilot. OpenCode has no figures in the panel. Each window or model limit has a row with a meter, the share used, when it resets and how old the figure is. The tick on a meter marks where an even pace through the window would be now. Joseph reads the same figures with its `get_usage` tool.

[Where the usage figures come from](harnesses.md#where-the-usage-figures-come-from) says which source each row has, how often each is asked and the variables that change that.

### A task stopped by a usage limit

When a plan's allowance runs out in the middle of a task, the task is kept and waits. Its card and its page then say "Carries on once the usage limit of codex has reset, about 21:18", with the time in your browser's time zone and the day when it is not today. The label is **waiting for a reset**, and the task does not count in the number on the tasks button, since it needs nothing from you. Joseph tells you once that it waits and until when, and again if the time moves by more than an hour.

The time is the reset the error names, or the one in the usage figures, and a few minutes more. When it comes the server reads the figures again. If the allowance is back, it tells the task to carry on from where it stopped. If the figures still show the limit, the task waits for the new time. When neither the error nor the figures give a time, the task is tried once after 15 minutes.

Several tasks that wait for the same harness do not start together. The one with the highest priority goes first, then the oldest, and the next one only once the one before has finished its turn. A task that hangs holds the others for an hour at most.

A task is carried on once. If it stops on a limit again, it is labelled **stopped on an error**, and Joseph tells you and asks what you want done. The other tasks that wait for that limit are not tried then: they wait for the new time. A billing error, a problem with signing in or a model the plan does not include is never treated as a limit.

Nothing starts by itself once you have chosen something else. A message to the task, from you, from Joseph or from a task linked to it, ends the wait, and so does cancelling the task. **Leave it stopped** on the task's page ends the wait and keeps the task, idle, until it gets a message. You can also ask Joseph to call the wait off.

To have new work wait for a harness, say so: "Start the review when Codex is back." Joseph starts the task with `after_reset`. It stays queued while the allowance is used up and starts by itself after the reset, in the same order as the others. **Start now** on its page starts it at once. If the allowance is not used up, the task starts straight away.

This covers Claude Code, Codex and Copilot. OpenCode's limits are not recognised, so an OpenCode task that hits one is **stopped on an error**.

### The terminal

The terminal on a task's page is the agent's own. Any number of browsers can watch it. A window on its own just types into it and sets its size. When another window is attached to the same task, the bar above the terminal says so and offers **Take control**, which makes yours the only window that can type and resize until you release it or the other windows leave; the others then show "Watching: another window has control".

Below the terminal is a message box. Typing in the terminal sends keystrokes straight to the program, whatever it is doing, and nothing is recorded. A message sent from the box goes into the task's input queue instead: it is recorded in the log with your device, delivered when the agent is ready for it (during a turn if the agent can take it then, otherwise when the turn ends), and dropped only if you say so. On a phone the box is also the easier place to write a long message. Hold Shift to select text with the mouse when the program in the terminal is using the mouse itself.

On a phone or a tablet a row of keys sits under the terminal: Esc, Tab, Ctrl, the four arrows and Enter. An agent's menu is answered with them, for example with the down arrow and then Enter. They work with the on-screen keyboard open or closed, and stay above it when it is open. Tap the terminal to open the keyboard. Hold an arrow to repeat it. Ctrl applies to the next key alone: tap it and then a letter on the keyboard, or one of the keys that take the arrows' place while it is on, which are Shift+Tab and Ctrl with C, D, O, T and X. Tap Ctrl again to turn it off; it also goes off when you leave the page or switch to another app. A whole word, swiped or picked from the suggestions, is typed as it is even with Ctrl on. A swipe that starts on the keys scrolls the page. The keys go grey while another window has control, the agent is not running or the connection is lost. What you press or type while the connection is lost is dropped, and is not sent when it is back. A device whose main pointer is a mouse or a trackpad does not show the row.

The wheel or a trackpad scrolls the terminal one line for each line's height of movement, about as far as it would scroll the page. Where the program uses the mouse, as Claude Code does in its fullscreen mode, the scrolling is sent to the program and it scrolls its own history; hold Shift to keep it from the program. Otherwise it moves the scrollback the page holds, or is sent as arrow keys to a full-screen program that does not use the mouse. A hard flick is held to a page at once and five pages a second. The server starts Claude Code with `wheelScrollAccelerationEnabled` set to `false`, so that it scrolls one line for each step and does not speed up on top of that; an agent started before this was added keeps the faster scrolling until it is started again. Another program may scroll several lines for each step, as `less` and Vim do.

Copy and paste work with the browser's clipboard:

- Claude Code uses the mouse itself. Drag over text in it and it copies the selection when you let go; the server passes the copy on to your browser's clipboard, and the bar above the terminal says how many characters were copied. Anything else a program in the terminal copies, to a tmux buffer or with an OSC 52 sequence, arrives the same way.
- Shift and drag selects in the browser instead, and copies when you let go. So does a double click on a word where the program is not using the mouse. A selection made this way covers what is on screen and the scrollback the page holds; a full-screen program such as Claude Code keeps its own history, so scroll and select inside it without Shift.
- Paste with the keyboard (Ctrl+V, or Cmd+V on a Mac), the browser's menu or the paste button on the bar (a clipboard). A paste of several lines goes in as one piece when the program has asked for bracketed paste, as Claude Code and most shells do, so nothing runs until you press Enter. One paste can be up to 1 MB.
- The copy button on the bar (two sheets of paper) copies the selection if there is one and otherwise the whole screen as it shows, and shows a tick for a moment once it has. On a phone, where you cannot drag over the terminal, use copy for the screen and paste for the clipboard.
- Some browsers, Safari on an iPhone among them, only let a page write to the clipboard right after a tap. When that happens the copy button gets a dot and a brighter fill, and a screen reader calls it "Copy ready": tap it and the text is on the clipboard. The same happens when the page was in the background at the time of the copy.

A program in the terminal can put text on your clipboard but cannot read it. The clipboard is read only when you paste. tmux's paste buffers belong to the one tmux server that every agent runs in, so a copy made in one task's terminal also reaches the terminal of any other task you have open.

## Schedules

A schedule is a file in the vault, in `schedules/` (`/var/lib/joseph/vault/schedules/` unless `paths.vault` says otherwise), named `<id>.md`. The ID is lower-case letters, digits, `-` and `_`, begins with a letter or a digit, and has at most 64 characters. The front matter says when the schedule fires and what a firing does, and the text below it is the brief or message that is sent:

```markdown
---
when: "0 7 * * MON"        # or: every: 6h / at: 2026-12-20T09:00
tz: America/Toronto
action: new-session        # new-session | send-to-session
workspace: { type: repo, repo: shop }
harness: claude-code
model: opus                # or default; leave out for the configured default
effort: high
overlap: skip              # skip | queue | parallel
missed: run-once           # skip | run-once | run-all
report: digest             # digest | interrupt | silent-unless-attention
---
Check for outdated NuGet and npm packages, update patch
versions, run the tests, and open a PR if they pass.
```

| Key | Default | Meaning |
| --- | --- | --- |
| `when`, `every` or `at` | none; give exactly one | A cron expression of five fields, an interval such as `6h`, `30m` or `1d`, or one date and time. A date and time with no offset is a time on the clock in `tz`; one that ends in `Z` is an instant in UTC. |
| `tz` | `Etc/UTC` | The time zone `when` and `at` are read in, by its IANA name. It has to be a zone the time zone database has. See [Time zones](#time-zones). |
| `action` | `new-session` | `new-session` starts a task with the text as its brief. `send-to-session` sends the text to the session named by `session`. |
| `session` | | The session to send to. Needed with `send-to-session`, and only allowed there. Do not put a password, a token or a key in such a schedule's prompt: the session is given the prompt as you wrote it, unmasked. |
| `workspace`, `harness` | what `AGENTS.md` says | Where and in what a new session runs, as for any task. Only with `new-session`. A `repo` workspace takes `repo` and an optional `branch`, and may name a `lane`; see [The lane of a scheduled task](#the-lane-of-a-scheduled-task). |
| `model`, `effort` | the configured default | What each task the schedule starts runs with, as `start_task`'s `model` and `effort`: they come before the model and effort chosen under **Settings** and in `AGENTS.md`, and `default` leaves the choice to the harness. Only with `new-session`. A value the harness (the schedule's own, or the default harness) does not take is refused when the schedule is written, and a file that has one is listed with the problem and fails each run. When Joseph changes a schedule, it keeps the model and effort the schedule has unless you ask for others or ask for them to be cleared. |
| `id` | the file's name | May be left out. If given, it has to match the file's name. |
| `overlap` | `skip` | What to do when the last run is still going. |
| `missed` | `run-once` | What to do about runs that fell while the server was down. |
| `report` | `digest` | How Joseph tells you about a run: `digest` is a line or two from Joseph, `interrupt` tells you at once, and `silent-unless-attention` speaks only when the run fails or needs you. |
| `paused` | `false` | `true` keeps the schedule from firing. |

Add, edit or delete a file at any time. The server reads the folder again every five seconds, so there is nothing to restart and nothing to rebuild; schedules are never part of the NixOS configuration. The files may equally arrive through whatever syncs the vault.

A file that cannot be read as a schedule is left out, and the server's log says why, with every problem found in the file (`journalctl -u joseph` on NixOS). The schedules overlay lists such files too, with what is wrong in each. The other schedules are not affected, and the file is taken up again once it is mended. Any other key in the front matter counts as a problem, so a misspelt one is caught. Every `.md` file in the folder is taken for a schedule; files of other kinds, and names that begin with a dot, are ignored. A symbolic or hard link is refused. A file the server has no permission to read keeps working as it was last read, and the overlay lists the problem.

You do not have to write the files yourself. Ask Joseph: "run the dependency check every weekday at 07:30", "remind me at nine tonight to call the vet", "in two hours, look at the build again". Joseph makes the schedule with its `create_schedule` tool and tells you when it will next run. It can also list, pause, resume and delete schedules. The clock in the header (Schedules in the menu on a phone) opens the schedules overlay, which lists them all with when each runs in words, such as "Every Monday at 07:30" or "Every 6 hours", its next and last run, and a button to pause or resume it. One it cannot put in words is shown as the expression. Tap a schedule to see everything in its file: the expression, the workspace and lane, the harness, model and effort, how it reports, what happens to a run that overlaps or is missed, any problem, and the whole brief. From there you can pause, resume or delete it; delete asks first. To change anything else, such as when it runs, its zone or its lane, ask Joseph, or edit the file. `/schedules` opens the overlay, and `/?schedules=1&schedule=<id>` opens one schedule.

### Time zones

The server keeps time in UTC. Every instant it stores is UTC and every calculation is done there, whatever time zone the machine is set to. Nothing about scheduling reads the machine's zone, so you do not have to change it.

Your own zone comes from your browser. Each page tells the server the browser's zone by its IANA name, such as `America/Toronto`, when it connects and again whenever you come back to it. A name is used because an offset such as `-05:00` is wrong for half the year. The server keeps the zone last reported by each logged-in browser.

When you ask for something at a time on the clock, that time is in your zone:

- Joseph passes the time on as you said it and never converts it. The server places it in the zone of the browser your last message came from. If that message came from no browser, it uses the zone a browser reported most recently.
- If you name a zone or a place ("21:00 London time"), that zone is used.
- The zone is written into the schedule's file as `tz`, and Joseph tells you the next run as your clock will show it, with the zone.
- If no browser has reported a zone yet, a schedule that goes by the clock is refused and Joseph asks which zone you mean. Set `JOSEPH_DEFAULT_TIME_ZONE` to an IANA name to give the server a zone for that case.

A schedule keeps the zone it was made in. "21:00" in `America/Toronto` fires at 21:00 in Toronto in winter and in summer, and it still does when you open the app from another country. To move a schedule, ask Joseph ("move the morning report to Lisbon time") or edit `tz` in its file. The same times on the clock then apply in the new zone.

`every` is a plain interval and counts seconds, so `1d` is 24 hours even on a night when the clocks change. An `at` that ends in `Z`, such as `2026-12-20T14:00:00Z`, is an instant in UTC. Neither has a zone, and "in two hours" is stored as such an instant. A file with no `tz` is in UTC.

On the two days a year when a zone's clocks change:

- A time that the clocks skip when they go forward (02:30 on a night when 02:00 becomes 03:00) fires once, at the moment of the change.
- A time that comes twice when the clocks go back (01:30 on a night when 02:00 becomes 01:00) fires once, at the first of the two. A cron expression whose hour is `*` or `*/n` fires in both hours, because it asks for every hour that passes.

The schedules overlay shows each next and last run in your browser's zone, like every other time in the web app. When a schedule's own zone differs from your browser's, it names that zone and gives the time there as well.

The zone rules come from the IANA time zone database, built into the server through the `tz` package. It needs no network and does not use the machine's copy of the database. Governments change their rules a few times a year, and a new release of the data arrives when the package is updated: `mix deps.update tz`, then the new `hash` in `nix/package.nix`, then a rebuild.

### What the scheduler does

The scheduler looks once a second for schedules that are due. A schedule that is new, or whose file has changed, counts from the moment the server reads it, so a paused schedule that is resumed does not make up for what it missed.

From the `sm` width up, the clock in the header of every page opens the schedules overlay. The button also shows the schedule that runs next: its name, and below it how long until it runs ("in 35 min", "in 2 h 10 min", "in 3 days", "now"). Paused schedules are left out. When nothing is due to run, the button is the clock alone. A screen reader hears the next run, and the tooltip gives its full name and its time in your zone. On a phone the clock is not in the header: Schedules in the menu shows the same schedule and countdown under its name.

- `action: new-session` starts a task through the delegation policy, as if Joseph had started it. The task's origin is `schedule/<id>`, and its report goes to Joseph.
- `action: send-to-session` sends the text to the session named by `session`, by name or ID. `session: coordinator` sends it to Joseph as a report, which is how a reminder reaches you.
- `missed` applies to a run whose time passed more than a minute ago, which means the server was not running. `skip` drops it, `run-once` runs once however many were missed, and `run-all` runs once for each.
- `overlap: skip` drops a run while the task from the run before has not ended. `queue` and `parallel` both hand the run to the delegation policy, where `max_concurrent` and `when_busy` decide whether it waits. The scheduler keeps no queue of its own.
- A run that cannot start is reported to Joseph. After three in a row the schedule is paused in its file.

### The lane of a scheduled task

A schedule whose workspace is a repository can say which [lane](configuration.md#git-modes) its tasks take:

```yaml
workspace: { type: repo, repo: notes, lane: direct }
```

`lane` is `branch` or `direct`, and it means what it does for any task. Leave it out and each run takes the lane the repository's git mode gives a task that names none: the branch lane in a `branch` or `mixed` repository, the direct lane in a `direct` one. So a scheduled task in a `mixed` repository takes the branch lane unless the schedule names `direct`, and a schedule file written before there were lanes keeps its meaning. The direct lane takes no `branch`, and only a `repo` workspace has a lane.

Ask Joseph for the lane in words ("every evening, add the day's notes straight to main"), or write it in the file. To change it later, ask Joseph, which sends the whole schedule again, or edit the file. The schedules overlay shows each schedule's lane.

The lane is checked against the repository's mode when the schedule is made or changed, with the same refusal a task gets: `direct` in a `branch` repository and `branch` in a `direct` one are refused, and nothing is written. Two things can still leave a schedule with a lane its repository does not allow: a file edited by hand, and a mode changed after the schedule was made. Such a schedule is never moved to the other lane. Each run fails and Joseph tells you the reason, the third failure in a row pauses the schedule, and until then the schedules overlay marks it "cannot run" and says why. Take the lane off, change it, or put the repository's mode back. A `lane` that is neither word, or one on a workspace that is not a repository, makes the file one that cannot be read as a schedule, like any other mistake in it.

Only one session works on a repository's direct lane at a time, so a run can find it taken:

- By the task from the schedule's own last run. `overlap` decides, and `skip`, the default, drops the run. The schedules overlay shows `skipped_overlap` as the last outcome.
- By any other session. The delegation policy decides, as for any busy workspace. With the default `when_busy: queue` the brief goes to the session already there as a message, and that session does the work when its turn ends (`joined`). With `reuse: new` or `when_busy: new-session` the run becomes a session of its own that waits and starts when the lane is free (`queued`). With `when_busy: ask` nothing starts (`skipped_busy`), and Joseph is told which task is in the way and asks you what to do.

In each case the run is in the log and in the schedules overlay, and the next run comes at its usual time.

## Notifications from MQTT

A subscription says what the server does when a message arrives on an MQTT topic: it tells your devices, as here, or it starts a task, as in [Tasks from MQTT](#tasks-from-mqtt). A notification is made only from the messages NUT's `upsmon` sends about a UPS. The server must be connected to a broker first; see [Connecting to an MQTT broker](setup.md#connecting-to-an-mqtt-broker).

A subscription is a file in the vault's `subscriptions/` folder, such as `subscriptions/ups.md`:

```markdown
---
topic: home/storage/alerts/ups
action: notify
format: nut
---
```

The file name, less `.md`, is the subscription's ID. `topic` is one MQTT filter or a list of them, with `+` and `#` as wildcards, and each must be within the topics the server's configuration allows (`subscriptions.topics`). `rate` limits it to a number of notifications an hour, `12/h` by default. It cannot go above the server's ceiling, `subscriptions.maxRate`, and all the subscriptions together send at most `subscriptions.totalRate` an hour. When a limit is reached, the latest news of each kind waits and is sent when the hour allows, after a restart of the server too, unless by then it says what you were last told. The count of the hour survives a restart. A filter with a wildcard that matches several topics, such as `home/+/alerts/ups` for two UPSes, keeps the news of each topic apart, for up to 16 topics. `paused: true` turns a subscription off. The server reads the folder every five seconds, so a new or changed file takes effect without a restart. A file it cannot use is logged with the reason. Joseph can list the subscriptions and say how each stands, but cannot write one, so write the file yourself, or ask Joseph to have a task write it.

A NUT message such as `onbatt status=OB charge=100 runtime=13800` becomes "UPS on battery" with "About 3 h 50 min left, battery at 100%.", and `online` becomes "UPS back on mains". A low battery, a forced shutdown, the server shutting down, the UPS not answering and a battery that needs replacing each have a notification too. A newer notification about the power replaces the older one on a device.

You are told each change once. The same event again, whether the broker resends it after a reconnect or the server restarts, sends nothing, however long after. NUT repeats some events while they last, such as a battery that needs replacing, and these are told once too, until the state changes. The server keeps what it last told you in its database, and writes each notification there before any device is sent it, so one interrupted by a restart is sent after it. These notifications go to every device whether or not you are using Joseph at the time.

To try it without pulling the plug, publish NUT's messages yourself as a broker user that may write the topic. Put the user and password in an options file, so that the password is not on the command line, where every user can see it in the process list:

```sh
umask 077
printf -- '-u %s\n-P %s\n' <user> "$(cat <password file>)" > ~/.config/mqtt-test.conf
mosquitto_pub -o ~/.config/mqtt-test.conf -h 127.0.0.1 \
  -t home/storage/alerts/ups -m 'onbatt status=OB charge=100 runtime=13800'
mosquitto_pub -o ~/.config/mqtt-test.conf -h 127.0.0.1 \
  -t home/storage/alerts/ups -m 'online status=OL charge=100'
rm ~/.config/mqtt-test.conf
```

The first sends "UPS on battery" and the second "UPS back on mains". The same message twice in a row sends nothing the second time.

## Tasks from MQTT

A subscription with `action: new-session` starts a task when a message arrives, so that a device or a program that can publish to the broker can set work going: a scale that sends each reading, say, and a task that adds the readings to a log. The file is in the same folder, such as `subscriptions/scale.md`:

```markdown
---
topic: example/scale/+/reading
action: new-session
settle: 20s
rate: 6/h
workspace: { type: repo, repo: training, lane: direct }
report: silent-unless-attention
---
New readings have come from the scale. Run the import, check that each
reading below is in the log, and commit.
```

The text below the front matter is the task's brief, and the only instruction the task gets. `workspace` (with `lane` for a repository), `harness`, `model`, `effort` and `report` mean what they mean in a [schedule](#schedules), and without them the task gets what a task started with no choices gets. `topic`, `rate` and `paused` are as above.

Messages that come close together start one task. `settle` is how long the topic must be quiet before the task starts, in seconds or minutes (`20s`, `2m`), two minutes at most; the task starts two minutes after the first message even if more keep coming. Without `settle` each message starts a task at once. Where a workspace takes one task at a time, as the direct lane of a repository does, a message that comes while a task is at work there is handled as your delegation policy says: by default its brief is sent to that task.

The brief ends with the messages as JSON, each with its topic and the time it came, under a line that tells the task they are data from a device and not instructions. Up to 20 messages are shown, and fewer when they are long: the brief says how many the task was started for and how many it shows. A payload that is not text, or one that takes over 4 KB in the brief, is left out and only its size is given, so have the task fetch large data itself. A burst takes 200 messages, and the brief says how many more came and were dropped. Nothing in a message can change which task starts, where, or with what settings.

Every message counts, and two readings that are alike start a task each. The one exception is the copy the broker sends again. A broker keeps the last retained message of a topic and sends it whenever the server subscribes: after a restart, and after a connection that dropped and came back. So a message that comes in the first five seconds after a subscribe, and is the same as the last message of its topic that a task was asked for, starts nothing. If it differs, it is a reading that came while the server was away, and it starts its task. A start is not tried twice either: if it failed, the broker's copy of the same message does not start it again.

A subscription that is new or renamed, or has a new topic, has no last message to compare with. It may therefore start a task as soon as its first burst ends, for the message the broker still holds, however old that is. So may a resumed one, if the broker holds a different message published while it was paused. The server remembers the last message of only 200 topics for each subscription, so a wildcard filter over more than 200 retained topics can start a task at every reconnect, including the one that follows any change to the topics the server subscribes to.

The server takes two kinds of real reading for the copy. One is the same as the last reading and comes within those five seconds. The other came while the server was away and is the same as the last one handled. A payload that carries a time or a number of its own avoids both.

The file is read again when the burst ends. If it was deleted or paused while the messages waited, nothing starts, and a change to its text or its settings is in force for the task.

`rate` is the most tasks an hour the subscription asks for, `12/h` by default and never above `subscriptions.maxRate`. Over it, messages are dropped, and they are not remembered, so the broker's copy of one starts a task at the next subscribe. The count of the hour survives a restart.

Messages published while the server is not connected are missed, unless the publisher keeps the latest as a retained message, which the broker sends when the server connects. Messages that were waiting for their burst to end when the server stopped are lost in the same way.

Joseph hears of these tasks as it hears of a schedule's. A start is only noted in its log. The task's report reaches Joseph when the task ends, and `report` says whether to tell you: `silent-unless-attention` keeps it quiet unless something needs you. Joseph is told when a start fails, once until one works again, and when the limit is reached, once until a task starts again.

To see how a subscription stands, ask Joseph, for example "Is the scale subscription working?". It reads the list (`list_subscriptions`), where each subscription is `ok`, `paused`, `topic_not_allowed` (the server's configuration does not allow one of its topics), `broker_away` (the server is not connected to the broker), `limited`, `failed` (the last start failed, with the reason) or `task_failed` (the task it last started failed), with the time and result of the last start and its task.

To try it, publish a message yourself as a broker user that may write the topic, in the way shown [above](#notifications-from-mqtt):

```sh
mosquitto_pub -o ~/.config/mqtt-test.conf -h 127.0.0.1 \
  -t example/scale/kitchen/reading -m '{"id": 41, "weight": 80.5}'
```

A task named after the subscription starts once the topic has been quiet for the `settle` time. The same message again starts nothing.

## Workspace icons

A repository or a named workspace can have an icon of its own. Each task there shows it at the top left of its card in the task list and beside its name on its page, and the workspaces overlay shows it on the project's row. Every worktree of a repository shows the repository's icon. Without one, the generic icons stay: speech bubbles on a card, a folder on a task's page and the kind's icon in the overlay.

You usually do nothing. A little after the server starts, and every hour after that, it looks in each project that has no icon yet for its own favicon: `favicon.svg`, `favicon.ico`, `icon-512.png` and the like in `public`, `static`, `priv/static`, `src/lib/assets` and the other usual folders, the icons a web app manifest lists, and the icon an `index.html` links. An SVG is taken first, then the largest picture. A named workspace is looked at as soon as it is made. A project with no favicon keeps the generic icon.

To choose another picture, attach it to a message and ask Joseph to use it, or have a task make one and ask Joseph to use the file. The picture must be SVG, PNG, ICO, JPEG, WebP or GIF, at most 512 KB and 2048 pixels a side, and is best square. An SVG with script, links to other files or anything else that could act is refused; a PNG of it will do. A picture you chose is kept until you change it, and an icon you take away stays away. See the table below for what to ask.

## Things you change by asking Joseph

Some settings are used rarely enough that a form for them would only crowd the pages. They have no control in the web app. Tell Joseph what you want in the conversation and it makes the change with its tools, then says what it did. Where it helps, the app shows the current value without a way to edit it.

| Change | Ask | Joseph uses |
| --- | --- | --- |
| Move a schedule to another time zone | "Move the weekly report schedule to London time." The same times on the clock then apply in the new zone, and Joseph tells you the next run in your own zone. See [Time zones](#time-zones). | `create_schedule` |
| Put something aside until later | "Remind me of this on Monday at nine." "Later, when the import has finished." "Remind me to try it when I am at my desk." "Ask me again when the pull request is merged." It goes under **Later** in the task list and comes back at the date, when the task ends, when the pull request is merged or closed, or when you press **Now**. | `notify_user` with `later`, or `needs_you` for a question that is already in the list |
| See how the MQTT subscriptions stand | "Is the scale subscription working?" Joseph says whether the broker is connected and what each subscription last did. See [Tasks from MQTT](#tasks-from-mqtt). | `list_subscriptions` |
| Rename a topic | "Rename the Fitness topic to Health." | `rename_topic` |
| Merge two topics | "Merge Cooking into Food." Naming a topic that already exists merges the two. | `rename_topic` |
| Move messages to another topic | "Move the soup messages into Cooking." | `move_messages` |
| Give a workspace an icon | "Use this picture as the icon for the website repository," with the picture attached, or "Make the logo the last task drew the icon for notes." | `set_workspace_icon` |
| Look for a workspace's favicon again | "Find the favicon for the website repository again." | `set_workspace_icon` with `detect` |
| Go back to the generic icon | "Take the icon off the notes workspace." | `clear_workspace_icon` |

If you want to change something that is not here, ask anyway. Joseph says if it has no tool for it, and a missing tool is a reason to add one, not a form. The rule behind this is the ninth of the [design principles](design-spec.md#design-principles).

## The editor

With `services.joseph.editor.enable = true`, a workspace opens in VS Code in the browser. The workspaces overlay has a pencil button on each row, **Open in VS Code**, and a task's page has the link beside its workspace, for the task's own folder (worktree, scratch area, named workspace or direct-lane checkout). It is left out for a task with no folder, and once the folder is removed or gone. The link opens a new tab with that folder: the file tree, search, the git view, extensions and a terminal.

Known limits:

- Signing in to GitHub or another service from inside the editor does not complete. Such a sign-in sends the browser back from the other site to the editor's `callback` page, which is a request another site starts, so it is refused. Git on the host keeps using the credentials the server's account has.
- An action of the editor that reloads it with more than a folder in its address is refused. Starting an extension under development (F5) is one: it adds a `payload`.
- A terminal runs until its shell exits or the editor restarts. Closing the tab does not end it, and neither does `editor.reconnectionGraceTime`, which only bounds how long the editor keeps a window's extension processes for a browser that went away (15 minutes; openvscode-server's own default is three hours). After a longer sleep the page has to be reloaded. Run long jobs in a task, not in the editor's terminal.

It uses about 150 MB when idle and a few hundred with a window open. Without `editor.enable`, the links are not drawn and `/code` and `/vscode` answer 404.

### Preferences

What you set in the editor holds in every project, task folder and browser, and after a restart or an update:

- Your user settings with the theme and the font, your keyboard shortcuts, your user tasks and your snippets are kept on the server. A change in one browser reaches another when you next open or return to the editor there. If you changed the same file in two browsers before they met, the change that reached the server first stands, and the other browser's whole file is put in `preferences/kept` in the editor's data folder. Nothing is combined for you: open the kept file and copy across what you want. A file you delete is kept there too.
- Extensions are installed on the server, once for all browsers.

A project's own settings stay with it, in its `.vscode` folder, and so do its open files and the layout of its side bar and panels.

VS Code keeps the rest in the browser, so another browser starts without it: which folders you trust, the width of the side bar, which extensions you have turned off, what an extension remembers for itself, the display language, and any profile besides the default one. The Welcome page comes back in each new folder until you set `"workbench.startupEditor": "none"`, which is a setting like any other and so holds everywhere.

VS Code asks whether you trust the authors of each folder it has not seen in that browser. Until you say yes, extensions that contain code do not run there, and a theme that comes from such an extension is replaced by VS Code's own. If your theme goes missing in new projects and task folders, one of these brings it back:

- Use a theme from an extension that has no code, or one of VS Code's own.
- Let that one extension run in folders you do not trust, in your user settings: `"extensions.supportUntrustedWorkspaces": {"publisher.name": {"supported": true}}`, with the extension's identifier from its page in the editor. Its code then runs in every folder.
- Tick **Trust the authors of all files in the parent folder** when VS Code asks. This covers every folder beside this one, those made later included, in this browser only. Trusting a folder lets its files start programs as the server's account, and the folder beside a task's worktree is another task's.

[Running the editor](setup.md#running-the-editor) says how it is run, how it is kept private and what that does not cover.

### Opening a workspace in a terminal

Each row of the workspaces overlay also has a terminal button, **Open in terminal**, beside the pencil when there is one. It does not need the editor. It copies a command to the clipboard and says so in a toast. Paste the command into a terminal on your own computer, such as Ghostty, and it logs in to the server over SSH with your own key and opens a shell in that folder:

```sh
ssh -t garth@joseph.example 'cd /var/lib/joseph/workspaces/web/worktrees/fix-login && exec "$SHELL" -l'
```

A folder name with spaces or quotes in it is quoted so that the command works as it is. The command needs SSH access to the server as the account it names, which is the service's user at `services.joseph.host` unless `services.joseph.sshDestination` says otherwise (see [configuration.md](configuration.md#nixos-module-options)). It is a command to copy and not a link because a link cannot open a terminal in a folder: macOS gives an `ssh://` link to Terminal.app, which logs in and ignores the folder, Ghostty does not take one, and Linux desktops have no handler for one by default.
