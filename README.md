<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/banner-en.png">
  <img src="docs/images/banner-light-en.png" width="100%" alt="Scorpena for Mac. The download queue, main window and clip editor">
</picture>

<p align="center">
  <strong><a href="https://github.com/erickkey/Scorpena/releases/latest/download/Scorpena.dmg">Download Scorpena</a></strong> · <a href="#installation">Install</a> · <a href="docs/README.ru.md">Русский</a>
  <br>
  <sub>Free　·　macOS 13 or later　·　Apple Silicon and Intel</sub>
</p>

**Scorpena** downloads video and audio from YouTube, VK Video, Dzen, Vimeo, Instagram, TikTok and other sites. Already have the video on your Mac? Drag it into **Cut a clip**. You can trim local files and extract audio offline.

## Download a video

Copy the link and open Scorpena. The link appears automatically. Scorpena selects the highest available resolution. To save space, open **Choose quality** and compare the estimated file sizes.

| What you want | What to select |
| --- | --- |
| Video with sound | MP4, MOV, WebM or MKV |
| Silent video | Check **no audio** next to the quality setting |
| Audio only | MP3, WAV or M4A |

Click **Download**. When you download a video with sound, Scorpena checks the audio track and warns you if the sound cuts out or is missing entirely.

## Save several clips at once

Save a joke from a stand-up set, a moment from a podcast or interview, a line for a meme, or your favorite song from a concert. If you want several clips from the same video, mark them all on one timeline. Scorpena saves each as a separate file.

1. Open **Cut a clip**. Paste a link or drag in a video from your Mac.
2. Press <kbd>I</kbd> where you want the clip to start and <kbd>O</kbd> where it ends. You can also click **Start here** and **End here**.
3. Click **Preview the clip** to watch it on a loop. Zoom in on the timeline and drag the markers to fine-tune the cut.
4. Click **+** to add another clip and set its start and end points. Click a number below the video to switch between clips.
5. Choose a format and click the button in the bottom right. It shows how many clips you’ll save.

**Just need the audio?** Choose MP3, WAV or M4A. A 5 ms fade at each end of the clip helps prevent clicks. To extract audio from the entire recording, leave the original start and end markers in place.

<details>
<summary><strong>Keyboard shortcuts for trimming</strong></summary>

If you have several clips, changing the start or end point affects only the selected clip.

| Keys | Action |
| --- | --- |
| <kbd>Space</kbd> | Play or pause |
| <kbd>I</kbd> and <kbd>O</kbd> | Set the start and end points |
| <kbd>←</kbd> and <kbd>→</kbd> | Skip back or forward 5 seconds |
| <kbd>⇧</kbd> + <kbd>←</kbd> or <kbd>→</kbd> | Skip back or forward 1 second |
| <kbd>,</kbd> and <kbd>.</kbd> | Step back or forward one frame |
| <kbd>0</kbd> … <kbd>9</kbd> | Jump through the video in 10% steps. Press <kbd>5</kbd> to jump halfway |
| <kbd>⌘</kbd> + <kbd>Z</kbd> | Undo a change to the markers |
| <kbd>⌫</kbd> | Remove the selected clip when there’s more than one |

</details>

## Queue and history

**Queue.** Scorpena downloads up to three videos at once. As soon as one finishes, the next starts. Drag a video up the queue to download it sooner. You can pause downloads, quit Scorpena and resume them when you come back.

**Playlists.** Save one video or download the whole playlist to a separate folder. Choose the best quality for each video or set a limit for the entire playlist, such as 1080p.

**History.** Want another clip from the same video? Search by title or link, hover over the result and click the scissors. Scorpena opens the original video so you can pick another moment.

## Installation

1. Download [Scorpena.dmg](https://github.com/erickkey/Scorpena/releases/latest/download/Scorpena.dmg) and open it.
2. Drag Scorpena to **Applications** and wait for it to finish copying.
3. In the same window, double-click **Launch Scorpena**.

<details>
<summary><strong>What if macOS can’t verify the developer?</strong></summary>

Apple hasn’t notarized Scorpena. If you downloaded it from the official repository and trust the app, dismiss the macOS warning and keep the installer window open.

Double-click the gear in the installer. In **Privacy & Security**, find Scorpena, click **Open Anyway** and confirm.

If macOS says the file is damaged, don’t open it. Download a fresh copy from the [latest release](https://github.com/erickkey/Scorpena/releases/latest).

</details>

## Frequently asked questions

<details>
<summary><strong>Why does the preview look less sharp than the original?</strong></summary>
<p aria-hidden="true" style="margin:0 0 12px"></p>

Scorpena may use a lower resolution to start playing an online video sooner. When you save a clip, it uses the quality you selected below the preview.

</details>

<details>
<summary><strong>Why can I download some videos but not others from the same site?</strong></summary>
<p aria-hidden="true" style="margin:0 0 12px"></p>

Some videos require an account or a subscription. Scorpena can use your existing browser sign-in on this Mac. If it needs disk access to use Safari, it will explain how to grant it.

Scorpena can’t download videos protected by DRM. For a live stream, you’ll need to wait for the creator to publish a recording.

</details>

<details>
<summary><strong>Can I clear my history without deleting my videos?</strong></summary>
<p aria-hidden="true" style="margin:0 0 12px"></p>

Yes. Open **Advanced** → **Clean up now**. Select history, previews or unfinished downloads separately. You’ll see how much space you can free up before you confirm. Clearing history leaves your saved files in place.

</details>

<details>
<summary><strong>How do I change the language, appearance or download speed?</strong></summary>
<p aria-hidden="true" style="margin:0 0 12px"></p>

Click the gear in the main window. In **Advanced** you can set a download speed limit and choose English, Russian, Spanish, Chinese or Hindi. Click the sun or moon at the top of the main window to switch between light and dark mode.

</details>

<details>
<summary><strong>How do I update Scorpena?</strong></summary>
<p aria-hidden="true" style="margin:0 0 12px"></p>

When a new version is available, click **Update** at the top of the main window and confirm. Scorpena will restart on its own.

</details>

<details>
<summary><strong>How do I contact the developer?</strong></summary>
<p aria-hidden="true" style="margin:0 0 12px"></p>

Click **Feedback** at the bottom of the main window. Include your contact details if you’d like a reply.

If something goes wrong, Scorpena may send an error report to the developer. You can turn off automatic reports in **Advanced**.

</details>

---

[Support the project](https://tips.tips/000490838)　·　[All releases](https://github.com/erickkey/Scorpena/releases)　·　[Developer guide](https://github.com/erickkey/Scorpena/blob/main/docs/DEVELOPMENT.md)

<sub>Only download material you have the right to use.</sub>
