<img src="icon.png" width="128" alt="SubConvert logo">

# SubConvert

A small Mac app that converts videos and gets subtitles out of them. Everything happens on your Mac, nothing is uploaded, and there is no file size limit.

- **MP4 that plays in browsers.** Changes HEVC video and Dolby sound, which many browsers can't play, into H.264 and AAC. Copies the video untouched when browsers can already play it.
- **Subtitles burned into the picture**, in any language macOS can write.
- **Subtitles out of a video** as `.srt` or `.vtt`. If the video has none, it writes them from the speech.
- **Pick one language** when a film has several.
- Also makes smaller MP4 (HEVC), MKV, MOV, WebM, MP3, M4A and FLAC.

## Watch it with someone

[Private Party](https://gautamjaincoder.github.io/Privateparty/) is a free website for watching a film in sync, with a call and chat. When SubConvert finishes an MP4, click **Watch Together**: the site opens and Finder shows your file, ready to drag in. The **Private Party** link at the bottom of the window opens the site at any time.

The site can fix Dolby sound by itself. Use SubConvert for DTS and TrueHD sound, burned-in subtitles, or subtitles written from speech.

## You need

- A Mac with Apple silicon and macOS 26 or later
- ffmpeg, from [Homebrew](https://brew.sh): `brew install ffmpeg`

## Install

[Download the latest version](https://github.com/gautamjain9/SubConvert/releases/latest), unzip it, then drag `SubConvert.app` to Applications. It isn't signed with a paid Apple developer account, so macOS blocks it the first time. Open **System Settings > Privacy & Security** and click **Open Anyway**.

Or build it yourself, which avoids that step. It needs Apple's command line tools (`xcode-select --install`), not the full Xcode:

```sh
./build.sh
```

This puts the app in `~/Applications`.

## Good to know

- Subtitles written from speech have mistakes. Read them through before sharing.
- Picture subtitles (from Blu-ray and DVD) can be kept in MKV, but not turned into text or burned in.
- Burned-in subtitles are always white at the bottom. Colours, italics and positions are dropped.
- It never replaces your files. A second copy gets a number added to its name.

## Licence

MIT. ffmpeg is a separate program with its own licence and isn't included.
