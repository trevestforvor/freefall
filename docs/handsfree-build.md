# Freefall HandsFree for macOS

**Practice** uses a generated picture with two colored buttons. **Desktop
Guide** points and answers questions about an app you choose. It stays
read-only. **Actions** can press a supported button, focus a field or insert
text in one window. You can approve actions individually or enable hands-free
steps for one session. In **Glimmer Goals**, describe what you want and
let Glimmer on Olares choose the next step as the window changes. All
modes start with the microphone off.

## Check microphone input first

In **Practice**, select a microphone, choose **Start listening** and wait for
**Listening**. Say **“Click on the blue.”** The bars show input level.
**Speech detected** means Silero heard speech. **Transcribing** means
Phonon is working locally. A successful Glimmer response outlines the
color without sending a desktop click. Try **“Actually, green.”** A direct
color request works without a wake word only in Practice. Other modes
require **“Freefall”** for new requests.

If the bars stay flat, check the microphone’s mute button and input level
in **System Settings → Sound → Input**. Stop, refresh the input list and
choose the correct device. If the bars move but speech never finishes,
pause for a second in a quiet room. If you can click a color manually and
get an outline, the separate Olares inference path is working. Practice
mutes when the app goes into the background.

## Try Glimmer Goals

1. Start with a disposable app window containing an empty Search field and
   a Search button. The [sample app](#integration-and-verification) works
   for this. Choose **Glimmer Goals** and select the app under **Shared app**.
   Allow Screen Recording, Accessibility and microphone access when prompted.
2. Click **Start Goals** and bring the chosen window forward within 30 seconds.
   **This enables actions without per-step approval.** Only use a window
   you are comfortable sharing with Olares. Anyone in earshot can give a
   command while the microphone is on.
3. Say **“Freefall, show me results for blue sky.”** Glimmer can choose the
   Search field, enter “blue sky” and press Search. Check the displayed
   result. The model can misinterpret the goal or the window.
4. To change a pending goal before typing starts, say **“Actually, find
   green hills.”** Restate the whole replacement goal. Silero interrupts
   pending work as soon as it detects speech. Completed clicks and inserted
   text stay in place. If typing has started, check the field and begin a
   fresh request with “Freefall”.
5. Say **“Stop”** to cancel remaining work and keep listening. Press **Esc**
   to mute and end the session. Taking over with the mouse or keyboard can
   interrupt work. Switching away from the selected window ends listening.

Each goal has a 75-second limit and allows up to five actions plus one
final observation. Glimmer selects one control ID at a time from the
[supported native controls](#hands-free-steps) or the supported page
controls below. The Mac rechecks the target and can veto each step.
Glimmer cannot click arbitrary pixels or use controls such as Send or Delete.
It can type once per goal. The text must come from the current request,
and the Mac must verify that the focused field is empty. Use an app that
exposes named controls through macOS Accessibility.

## Try Glimmer on a web page

1. Open a trusted HTTPS page with an empty search box and a Search button.
   Try Google Chrome first. For a local practice page, run the command below
   from the checkout. It opens a fresh Chrome profile with page accessibility
   enabled and serves only the sample HTML on a temporary loopback port.

   ```sh
   .venv/bin/python -I tests/fixtures/handsfree-web/serve.py --demo
   ```

2. Choose **Glimmer Goals**, refresh **Shared app** and select your browser.
   If Chrome appears twice, match the number printed by the demo.
   Choose **Start Goals**, switch to the intended window within 30 seconds
   and click the page background so the address bar is out of focus.
3. Say **“Freefall, show me results for blue sky.”** Watch the preview before
   each action. Say **“Stop”** to cancel or **“Actually, find green hills”**
   to replace a pending search before typing begins. After typing starts,
   check what remains in the field before making a fresh request.
4. Press **Esc** to mute. To close the practice browser, press **Control-C**
   in its Terminal window. Your existing Chrome profile is separate.

### Navigate across pages

For a local three-page trial, use the following command in place of the
search demo. Select the Chrome process printed by the server, start Goals,
bring the demo forward and click the page background.

```sh
.venv/bin/python -I tests/fixtures/handsfree-web/serve.py --explore
```

Say **“Freefall, scroll down and open Mountain Trails, then open the Summit
Guide.”** Glimmer sees another observation after each action. It can scroll to
nearby accessible content, choose the visible Mountain Trails link, then
choose Summit Guide on the second page. All three pages use the same tab.
Say **“Stop”** to cancel pending steps or **“Actually, open Mountain Trails”**
to replace a pending request. A completed scroll or click stays in place.
Corrections after typing require a confirmed transition away from the
edited document. Check any text that was already entered.

The first goal binds the session to the foreground browser window, active
document and viewport. Chromium may need a few seconds to enable full
Accessibility for that browser process, including its other tabs. The
request ends with the session. Freefall only shares the selected page.
Link navigation requires a verifiable selected tab and the exact checked
destination on the same origin (scheme, host and port). A search can also
load a recognized results URL containing the submitted query. Freefall
waits for a stable document before sharing the next image. Switching
tabs, an unexpected destination, or an unconfirmed transition stops
further steps. Check the browser before starting a fresh session. A site
can still redirect or open a tab in response to a press.

Scroll uses the browser’s Accessibility action to reveal a nearby element.
The distance varies with page layout. A page may have no suitable anchor.
Within a goal, Glimmer can scroll at most three consecutive times in one
direction. A link transition allows a new direction. The five-action
budget includes scrolls. Navigation is exclusive to Glimmer Goals.

**What works.** The page must expose uniquely named, visible, enabled controls
through macOS Accessibility. Examples include Search, Find and Filter fields,
plain Title, Description, Notes, Text and Body fields, matching Search or Find
buttons after a query, and buttons such as Grid View, List View or Show Details.
Use blank fields and include the words to type in your goal. Focus, selection,
length and the control under the preview point are checked before input.
The browser receives the entire literal in one Accessibility write to
a verified empty field. You can interrupt the preview or any later step.
Once that write starts, Stop cannot split or undo it. An unacknowledged
write stops the goal. Freefall never retries it.

**Limits.** The browser must expose its active document and controls to
Accessibility. Support varies across Chromium browsers and Safari. If the
page cannot be read, focus the document or try the accessible Chrome demo.
Browser toolbars, cross-origin links, embedded frames, login and payment pages, protected
fields, arbitrary editors and generic form submissions are outside this mode.
Only HTTPS and local loopback HTTP are eligible. Site scripts can react to
focus, typing or a click, and a page can mislabel its controls. Only use
trusted pages with content you are comfortable sharing with Olares.

## Try Desktop Guide

1. Open a harmless document in an app such as TextEdit. Keep it on the same
   desktop as HandsFree. Open **Freefall HandsFree** and choose **Desktop Guide**.
2. Use **Allow…** for Screen Recording and Accessibility. macOS manages these
   permissions under **System Settings › Privacy & Security**. If prompted,
   quit and reopen this copy of HandsFree. Press **Refresh** after any changes.
3. Select the app under **Shared app**. Start with a window whose entire
   contents you are comfortable sharing with your Olares. Click **Start Guide**
   and approve microphone access. Bring the chosen app forward within 30 seconds.
   Look for the **Guide · Mic on** indicator.
4. Say “Freefall, where is the Share button?” or “Freefall, what does this
   window show?” Pause briefly. The companion points without moving your
   mouse and shows any answer in a bubble. It stays available while listening.
5. To interrupt or revise the last question, say “Actually, where is Print?”
   within 30 seconds. Use “Freefall” again for a new question.
6. Say “Stop” to clear a question while keeping the mic on. **Click the stop
   square on the overlay or switch back to HandsFree to end listening.**
   Mute, Stop, or Escape while the HandsFree window is focused also end the
   session. Switching away from the selected app, locking the Mac, sleep,
   closing the window or five minutes of inactivity disarms listening.

If the app you want is missing, make one of its windows visible on the current
desktop and press **Refresh**. Password managers and HandsFree are excluded.
If a window is moved, replaced, hidden or no longer in front, the result may
be discarded. Ask again with the intended window in front. Another screen,
a menu, a popover or a second document can fall outside the captured region.
The model can misread or misplace controls, especially after scrolling.

## Try Actions

### Hands-free steps

1. In **Actions**, select a visible app, then enable **Hands-free steps**
   and click **Start Hands-free**. Bring one normal window of that app to
   the front within 30 seconds. The overlay will show **Auto steps · Mic on**.
   This starts one session without per-step approval. Anyone within earshot
   can issue commands. Start with a disposable window and no sensitive data.
2. Say **“Freefall, search for blue sky.”** Use an empty native Search field
   and a Search button in the same window. This shortcut means “click the
   Search field, then type blue sky, then click Search.” You can also say
   **“Freefall, click Show Sidebar, then click List View.”** Both controls
   must be available when needed. Speak the steps as one utterance.
3. The overlay indicates the current step before each change. **Speak to
   interrupt.** Silero cancels the remaining work at speech onset, even for
   speech that turns out to be unrelated. Say **“Actually, search for green
   hills”** before typing starts to replace the pending plan. Give the whole
   replacement request. Freefall drops all old follow-up steps.
4. **“Stop”** keeps the mic on. Use **Escape**, the overlay stop control,
   or switch away from the chosen window to end listening. Switching apps,
   ending the session or changing modes resets the switch. Selecting a
   different target also resets it.

Use a fresh **“Freefall”** after a request finishes or stops. If typing has
begun, check the field first. An interrupted insertion stays in place.
Freefall refuses a spoken correction that would add more text to that
partially completed request. It never undoes a click, clears a field or
resumes the old sequence.

In **Hands-free steps**, each request has a five-step, 30-second limit.
The Mac screens the full request, captures the selected window afresh
for each step and checks the resolved native control with
Freefall’s local safety gate. A failed check, changed window or manual
takeover stops the sequence. Earlier steps may already have taken effect.
There is no model-selected target, remote inference or automatic retry in
this mode. The selected app itself can still react to input or use the network.

- Supported button names include Search, Find, Next, Previous, Back, Show
  Sidebar, Hide Sidebar, Show Details, Hide Details, Expand, Collapse, Zoom In,
  Zoom Out and the List, Grid, Icon, Column and Gallery View buttons.
- Name a field explicitly, such as Search field, Find field, Filter field,
  Title field, Notes field, Description field, Text field or Body field.
  The app must expose a unique matching native control. Web content, secure
  fields, dialogs, terminal commands and consequential controls such as
  Send, Delete or Buy are unsupported.
- Type up to 120 characters on one line. In a sequence the field must be
  verifiably empty and, after another step, must be the exact field just
  focused. A standalone “Freefall, type blue sky” can insert at the current
  caret in an ordinary editable field with no selection. Never dictate secrets.
  Use reviewed Actions for visual targets or to check exact wording first.

### Reviewed actions


1. Start with a disposable document. Choose **Actions**, grant the same
   permissions as Guide, select **Shared app**, leave **Hands-free steps** off
   and click **Start Actions**.
   Bring the intended window forward within 30 seconds and keep it in front.
   Look for **Actions · Mic on**. If the input monitor fails, check
   **Accessibility** and **Input Monitoring** in Privacy & Security.
2. Say “Freefall, click the Search field” to focus a field or “Freefall,
   click Search” to press a button. For typing, put the cursor in an editable
   field with nothing selected and say “Freefall, type meeting tomorrow at noon.”
   A short pause after “type” helps Phonon distinguish it from “tight.”
3. Check the highlighted control, app, label and exact text. Use the mouse or
   trackpad to press **Click once** or **Insert once** within 15 seconds.
   Each reviewed action requires a fresh physical click. Voice and keyboard shortcuts
   cannot approve. Choose **Cancel** or let the card expire if anything looks
   wrong. Keep the pointer still after approving.
4. To revise a request within 30 seconds, say “Actually, click Next” or
   “Actually, type meeting on Friday.” New speech cancels pending work as
   soon as Silero detects it. A correction needs fresh approval. Say “Stop”
   or “Cancel” to withdraw the request and keep listening. Press **Escape**
   or click the overlay stop square to turn the mic off.

**Stopping cannot undo a click or remove text already inserted.** Typing
runs in small chunks. A correction inserts at the current cursor. Check the
window before retrying an interrupted or uncertain action.

Reviewed actions use macOS Accessibility and require one unambiguous native control.
Only selected button names such as Search, Next and Format are supported.
Web pages, dialogs, secure fields, chained commands and sensitive actions
such as Send or Delete are outside this mode. Dictation accepts one line
of up to 160 characters. It usually drops a final period. Check punctuation
in the preview. It never presses Return or uses the clipboard. An app can
still react to typing or a button press, so avoid sensitive workflows.

## What is shared

- The microphone feeds a bounded queue. While waiting for the selected app to
  come forward, audio is dropped. During listening, a local Silero worker
  classifies 32 ms frames. Only completed utterances go to the Phonon service
  on this Mac. The address check runs **after** local transcription. Anyone
  within earshot can interrupt or say the address phrase.
- Each Glimmer Goals observation sends the current goal, a fresh cropped
  image of the selected window, eligible control names, locations and
  focus or empty-field status, and the steps completed for this goal to
  the configured Olares endpoint. Images can include newly entered text
  and results. For browsers, the Mac masks pixels outside the verified page
  viewport before sending each image. Visible eligible link titles are sent as
  control labels. Link destinations, the document URL, browser identifiers
  and Accessibility handles stay out of the request. A URL or personal data
  printed inside the page can still be visible. Audio stays on the Mac. To give the steps yourself and keep
  planning on this Mac, choose **Actions** and enable **Hands-free steps**.
- For each accepted Desktop Guide question, the Mac requests **one image**
  of the chosen process's front normal window on one display, using
  ScreenCaptureKit. It sends the cropped JPEG, question and Guide prompt
  to the configured Olares endpoint. A correction includes the previous
  question. The previous image is never included. No audio, raw Accessibility
  tree, app list or continuous screen stream goes to the model.
- Reviewed Actions also captures the selected window for each proposal. Named controls
  and dictated text are checked locally. A visual request like “Freefall,
  click the blue button” sends one window image and a short description to
  Olares for a location hint. The image can include previously typed text.
  The model cannot supply text to insert or authorize an action. A local
  input monitor watches for keyboard and pointer activity to let you take over.
- Freefall checks process identity, window ID, position and permissions.
  Password-manager windows and recognized protected fields are masked.
  A failed focus or privacy check can block capture. Masking is best effort
  for custom controls and unfocused fields. **Visible documents, account
  details, secrets in ordinary text and other window content may be readable.**
  Keep sensitive material out of the selected window.
- The companion uses in-memory buffers and private subprocess pipes. It does
  not save screenshots, audio or conversation history. The separate Phonon
  service, gateway and model host control their own retention. Verify your
  routing and logging settings before using private content.
- New speech immediately cancels the active turn once Silero detects onset.
  Results from an invalidated request cannot update the overlay. A replacement
  waits for the preceding child to exit. Cancellation cannot retract an
  already transmitted request.

## Build and configuration

Use macOS 14 or later, Swift 6 Command Line Tools, uv and Python 3.12 or 3.13.
Run from the fork on the `feature/phonon-olares` branch. Create the environment
once, then install the worker and the pinned speech runtime.

```sh
uv venv --python 3.12 .venv
uv pip install --python .venv/bin/python -e . numpy==2.5.5 onnxruntime==1.23.2
uv pip install --python .venv/bin/python --no-deps silero-vad==6.2.1
sh scripts/build_handsfree.sh
```

The worker uses only the verified ONNX graph in the
[Silero VAD 6.2.1 package](https://pypi.org/project/silero-vad/6.2.1/).
The no-dependencies install deliberately skips the unused PyTorch wrapper
dependencies. A generic dependency check may report these as missing.
The worker verifies the graph hash and runs a silence check every time it
starts. Missing dependencies or a stalled detector stop listening.

The build produces `app/build/Freefall HandsFree.app` with the identifier
`ai.freefall.handsfree.dev`. It uses an ad hoc signature and the hardened
runtime with a microphone entitlement, outside the App Sandbox. macOS can
require permissions again after rebuilding. It depends on the absolute
checkout path recorded in `HandsFreeCheckout` and its editable `.venv`.
Keep the checkout mounted and trusted. Rebuild after moving it. The regular
Freefall app and installer are unchanged.

Start the existing Phonon 2.5 English service at `127.0.0.1:9877`. Its health
response must identify model `phonon-2` and profile `five-value-25-en`.
Configure a local-only OpenAI-compatible Olares vision and streaming route
at `/v1/chat/completions` under the Muse Glimmer 1.5 alias
`basalt-glimmer15-lowthink`. The client sends `x-smart-cloud: off`, rejects
redirects and does not select alternate providers. The gateway controls routing.

Keep `../HandsFree.local.json` one level above the checkout. Use an existing
scoped device credential in a separate file. Both files must be regular
owner-only files (`chmod 600`). Substitute the appropriate URL and key path.

```json
{
  "base_url": "https://switchboard.example.invalid/v1",
  "key_file": "/absolute/path/to/switchboard.key"
}
```

Launch with `open "app/build/Freefall HandsFree.app"`. Practice needs no
screen permissions. Click either color to check inference with the mic off.
Use **Start listening**, say “Freefall, point to the green button,” then
“Actually, the blue one.” Practice sends a standardized color request and
a generated image with two unlabeled element bounds.

## Integration and verification

The detector retains 500 ms of pre-roll, requires two positive 32 ms frames
for onset and 800 ms of quiet to finish. It rejects utterances longer than
30 seconds. It uses the [Silero ONNX state contract](https://github.com/snakers4/silero-vad/blob/v6.2.1/src/silero_vad/utils_vad.py)
with a continuous 24-to-16 kHz resampler. This is an independent implementation
of the listening and interrupt behavior inspired by
[LocalDive](https://github.com/EschatiaLabs/localdive/tree/v0.2.5).
Phonon receives a completed WAV. There are no partial transcripts or voice replies.

The Desktop Guide worker uses Freefall's Guide prompt, streaming provider, command
parser and safety gate. It accepts at most one pixel point and one short
answer after the full stream passes validation. A local `ClientSession` in
`.guide` mode runs the Guide executor, coordinate mapping, companion flight
and answer bubble. It does not start a second WebSocket session, input tap or
continuous capture. Practice keeps the existing indexed-element test.

Run the offline suites after installing the development dependencies.

```sh
uv pip install --python .venv/bin/python -e '.[dev]'
sh app/scripts/test.sh --filter 'HandsFree|DesktopActions|ActionVoice|ActionSequence|DesktopGuide|GlimmerGoal|WebGoal|WebNavigation|WebScroll'
.venv/bin/python -m pytest tests/test_handsfree*.py
```

These optional **desktop tests** activate a fresh copy of the bundled
FixtureApp. Grant the test runner Screen Recording and Accessibility and
leave the window in front. The first checks Guide capture and overlay.
The second authorizes fixed test actions in the fixture only, including
focusing Search, typing, clicking and interrupting an insertion. The third
uses macOS `say` and `afconvert` with local Silero and Phonon. It exercises
the approval panel with test-process-only events, corrects text, cancels
a click and interrupts typing. The fourth runs a hands-free search, checks
that a second search leaves existing text alone, stops after focusing the
field and replaces an unfinished search by voice. The **goals** test uses
the configured Olares service to plan against the disposable Search fixture
only. These tests use generated inputs. They do not record the microphone
or issue commands in your personal apps.

```sh
sh scripts/test_handsfree_fixture.sh
sh scripts/test_handsfree_fixture.sh actions
sh scripts/test_handsfree_fixture.sh speech
sh scripts/test_handsfree_fixture.sh sequences
sh scripts/test_handsfree_fixture.sh goals
```

With the desktop free and Google Chrome installed, run the opt-in web
test with `sh scripts/test_handsfree_web.sh`. It creates disposable Chrome
profiles, uses generated speech and checks the local page title after a
search, a stop and a replacement goal. It sends only the local fixture page
image and generated goal context to the configured Olares planner.
Run `sh scripts/test_handsfree_web.sh navigation` for the three-page trip,
a spoken stop and a correction. Both tests take foreground focus and use
synthetic speech instead of opening a microphone.

For a manual trial, open `app/build/HandsFreeFixture.app` after running a
fixture command. Choose the fixture under **Shared app** and bring its
window forward after starting. Try the search example above. It displays
local sample results. Close and reopen it for another empty field.

The following optional tests call the configured services on generated data.
The first measures model time for Practice. The second exercises Practice
and Guide with synthetic voice and images, including a correction. No real
microphone or desktop capture is used for these service tests.

```sh
FREEFALL_HANDSFREE_CONFIG="$PWD/../HandsFree.local.json" \
  .venv/bin/python scripts/check_handsfree.py --phonon --olares --elements --trials 20 --seed 8147

fixtures=$(mktemp -d)
say -o "$fixtures/green.aiff" "Freefall, point to the green button."
say -o "$fixtures/blue.aiff" "Actually, the blue one."
for color in green blue; do
  afconvert -f WAVE -d LEI16@16000 -c 1 "$fixtures/$color.aiff" "$fixtures/$color.wav"
done
FREEFALL_HANDSFREE_TEST_ROOT="$PWD" FREEFALL_HANDSFREE_TEST_WAV_DIR="$fixtures" \
  sh app/scripts/test.sh --filter HandsFree
```
