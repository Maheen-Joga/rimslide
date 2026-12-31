![Rimslide turns the edges of a Mac trackpad into brightness, volume and track controls](assets/banner.png)

# Rimslide

Slide one finger along the edge of your Mac trackpad to change the volume or brightness. Rimslide is a small menu bar app, written in one source file with no dependencies.

| Edge | Default |
| --- | --- |
| Left, slide up or down | Brightness |
| Right, slide up or down | Volume |
| Top, swipe left or right | Previous or next track |

- **Make it yours.** Choose what each edge does, how fast it moves and how wide it is. The settings window shows your finger live while you try it.
- **Feels built in.** It uses the normal macOS volume and brightness display, and you feel a tick on every step.
- **Stays out of the way.** The pointer holds still while you slide. Pointing, scrolling and pinching work as before.
- **Private.** It never connects to the internet and stores nothing but your settings.

## Install

You need macOS 12 or later and Apple's command line tools. The installer offers to get the tools if they are missing.

```sh
git clone https://github.com/Maheen-Joga/rimslide.git
cd rimslide
bash install.sh
```

Then turn on Rimslide in **System Settings > Privacy & Security > Accessibility**. It needs this to press the volume, brightness and media keys for you. macOS asks again after each update, because the app is built on your Mac and not signed with an Apple developer account.

To remove it, quit Rimslide and delete `~/Applications/Rimslide.app`.

## Good to know

- Apple has no public way to read raw trackpad touches, so Rimslide uses the private MultitouchSupport framework. A macOS update could break it.
- Brightness works on the built-in display. Most external monitors ignore the brightness keys.
- It has only been tried on one Apple silicon Mac so far. If something is off on yours, please [open an issue](https://github.com/Maheen-Joga/rimslide/issues).

## How it works

[`Rimslide.m`](Rimslide.m) has two parts. The gesture logic at the top is plain C: it decides whether a touch is a slide or normal pointing. The rest is the Mac app. The logic has its own tests, which run on any computer:

```sh
cc -x c tests/test_gestures.c -lm -o /tmp/test_gestures && /tmp/test_gestures
```

## License

[MIT](LICENSE)
