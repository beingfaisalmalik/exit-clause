# Demo video

[`exit-clause-demo.mp4`](exit-clause-demo.mp4), 2 minutes 34 seconds, 1920×1080, with captions in [`exit-clause-demo.srt`](exit-clause-demo.srt).

The middle section is a recording of [the demo page](../index.html) driving the deployed contracts on the public testnets on 4 December 2026. Both loops in it are on chain:

| In the video | Origin tx | Callback tx (Base Sepolia) | Origin block → callback block |
|---|---|---|---|
| Upgrade queued on Ethereum Sepolia, position 21 leaves vault B on Base | [`0xe644215d…`](https://sepolia.etherscan.io/tx/0xe644215d7832fc82cbd6b73d1ebc1cc0639f00fdffcb93e51550fffb842d9f06) | [`0xd32b385b…`](https://sepolia.basescan.org/tx/0xd32b385bf24d0ba518f199813dfdd3210bea02e5665e40cbafd48d00ff4d4ad3) | 1.8 s |
| Timelock on Base Sepolia queues a cut of its own delay, position 22 leaves vault A | [`0x6fe31ab5…`](https://sepolia.basescan.org/tx/0x6fe31ab5f8afbe71f2a01f0c7681e0ed8aecc55241eb9f4de27afb4948d71a30) | [`0x3b0739f1…`](https://sepolia.basescan.org/tx/0x3b0739f1a6c839a9b885a70d2503ca42afbb91ea77a72d9e42e125181c849df8) | 3.4 s |

How it was made, so nothing in it has to be taken on trust:

- The page was recorded as it ran. The times on the cards are the page's own, from block timestamps.
- Two stretches were cut out: 5.6 seconds of waiting while the deposit transactions for the first position were mined, and 3.5 seconds of a still screen near the end. Nothing between pressing an admin button and the funds arriving was cut or sped up.
- The table of earlier runs was hidden during the take so that the live card stays readable, and a dot stands in for the mouse pointer.
- The narration is a synthetic voice. The slides are stills.
- Positions 19 and 20 in the table are from a first take that was discarded because of a display bug in the page (a value shown as "NaN"), since fixed.
