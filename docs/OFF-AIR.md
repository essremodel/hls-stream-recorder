# Recording Denver TV off the air

The Denver7 web stream replaces TV ads with a "Denver7+ will be right back" slate, so a web capture never contains the real ads or promo spots. To get them you have to record the broadcast signal itself (antenna) or a pay-TV/streaming feed that carries the ads.

Research date: 2026-12-04. Nothing here was tested against a real tuner (see [LAN check](#lan-check-2026-12-04)). Items marked **UNVERIFIED** were not confirmed from a primary source.

## Recommendation

1. **Buy an HDHomeRun FLEX DUO ($109.99 list) plus an antenna. Skip ATSC 3.0 for now.** The ATSC 1.0 Denver signals are unencrypted per RabbitEars, so a 1.0-only tuner records KMGH, KUSA, KDVR, KWGN and KCNC (KCNC is UNVERIFIED, see below) with no DRM problem.
2. Run `ffmpeg` against `http://<ip>:5004/auto/v7.1` and write MPEG-TS segments. This gives ads, promos and the original broadcast captions (EIA-608/708) with no web-stream slate.
3. Only consider the FLEX 4K ($199.99 list) if you want 3.0 for its own sake. In Denver the 3.0 services for KUSA and KMGH are marked encrypted on RabbitEars, so the 4K falls back to the 1.0 service for those anyway.
4. A pay-TV login (YouTube TV, Hulu + Live TV and similar) is the fallback if antenna reception is poor. It is not scriptable without a DRM-capable player, and recording it may breach the provider's terms, so it is not covered further.

## Denver stations

All five are on Lookout Mountain (Golden), west of Denver, per RabbitEars. Source: [rabbitears.info/market.php?mktid=25](https://rabbitears.info/market.php?mktid=25) and the per-station pages at `rabbitears.info/market.php?request=print_station&facility_id=<id>`.

### ATSC 1.0 (what to record)

| Station | Network | Virtual ch | RF (physical) | Status |
| --- | --- | --- | --- | --- |
| KMGH | ABC Denver7 | 7.1 | RF 7 (VHF) | Verified, RabbitEars page. Listed as 7.3 in RabbitEars's RF.subchannel column; the 7.1 virtual number is what the tuner reports. |
| KUSA | NBC 9News | 9.1 | RF 9 (VHF) | Verified, RabbitEars page. |
| KDVR | FOX 31 | 31.1 | RF 36 (UHF) | Verified, RabbitEars page. |
| KWGN | CW | 2.1 | RF 36 (UHF), carried inside KDVR's 1.0 multiplex | Verified, RabbitEars page. |
| KCNC | CBS 4 | 4.1 | RF 35 (UHF) | **UNVERIFIED.** Came from a truncated summary of the RabbitEars market page. The KCNC station page was not read. |

No lock icon (encryption) appears on any of the KDVR, KUSA or KMGH 1.0 rows. 1.0 data is dated 2025-05-10 on RabbitEars (TSReader export), so a channel scan on the real tuner is the final authority.

### ATSC 3.0 (NextGen TV)

Host: KWGN-TV on RF 34 from Lookout Mountain (Nexstar operates it; [Nexstar launch release, 2020-12-23](https://www.businesswire.com/news/home/20201223005208/en/Nexstar-Media-Group-Launches-NEXTGEN-TV-in-Denver-Marking-the-Company%E2%80%99s-12th-Market-and-22nd-Station-to-Rollout-ATSC-3.0-in-2020)). RabbitEars lists these services on RF 34:

| 3.0 service | Station | Encryption on RabbitEars |
| --- | --- | --- |
| 34.1 / 9-1 | KUSA | Locked ("This subchannel is encrypted.") |
| 34.2 / 7-1 | KMGH | Locked |
| 34.3 / 31-1 | KDVR | No lock shown |
| 34.4 / 2-1 | KWGN | No lock shown |

KCNC 3.0 status was not established (**UNVERIFIED**). Channel plans change; re-check RabbitEars before buying.

## HDHomeRun models and the DRM caveat

Prices are list prices from the SiliconDust shop as found by web search on 2026-12-04 (not re-confirmed on the shop page; check before buying).

| Model | Tuners | ATSC 3.0 | List price |
| --- | --- | --- | --- |
| FLEX DUO | 2 | No | $109.99 |
| FLEX QUATRO | 4 | No | $149.99 |
| FLEX 4K | 4 (3.0 on 2 of them) | Yes | $199.99 |

DRM:

- SiliconDust's own forum says that if a 3.0 channel is DRM encrypted, the FLEX 4K uses the 1.0 version of that channel. Another forum answer says 3.0 DRM "does not work for consumers with any HDHR". A [Cord Cutters News article](https://cordcuttersnews.com/hdhomerun-adds-drm-support-to-its-ota-atsc-3-0-nextgen-tv-box-in-partnership-with-freecast/?amp=1) says SiliconDust added DRM support with Freecast, but that path is for the vendor's player apps. I found nothing showing that raw `:5004` streams of encrypted 3.0 services are ever available to `ffmpeg`. Treat encrypted 3.0 as not recordable.
- The lineup marks such channels with the tag `drm` ("requires the use of end-to-end copy protection"). A request for one can return HTTP 503 with an `X-HDHomeRun-Error` header (the API page's example is 811 "Content Protection Required (PRIME only...)"). Whether a Denver 3.0 channel gives exactly that error was not tested.
- So 3.0 buys nothing for this project: KUSA and KMGH are the ones you most likely want and they are locked, and 1.0 carries the same programs and ads.

## HDHomeRun HTTP API

From [info.hdhomerun.com/info/http_api](https://info.hdhomerun.com/info/http_api) (page last modified 2026-07-14):

| Purpose | URL |
| --- | --- |
| Device info | `http://hdhomerun.local/discover.json` (or `<deviceID>.local`, or the IP) |
| Channel list | `http://<ip>/lineup.json` (also `lineup.xml`, `lineup.m3u`) |
| Stream a virtual channel on any free tuner | `http://<ip>:5004/auto/v<channel>` e.g. `/auto/v7.1` |
| Force a tuner | `http://<ip>:5004/tuner0/v7.1` (`tuner0` to `tuner3`) |
| By RF frequency and program | `http://<ip>:5004/auto/ch<freqHz>-<program>` |
| Stop after N seconds | append `?duration=120` |

The stream is plain MPEG-TS over HTTP, not HLS. `transcode=` only works on EXTEND models, not on FLEX/CONNECT. An unknown channel returns 404; a busy tuner or a program that cannot be found or authorised within 5 seconds returns 503. First step after installing: `curl http://<ip>/lineup.json` and look for the five stations and any `drm` tag.

### Feeding it to ffmpeg

Simple capture, tolerant of reconnects, in the same style as the Denver7 web-stream recipe (the `-reconnect*` options are HTTP-protocol options, so they should apply to a `http://` TS source, but this was not run against a tuner):

```bash
HDHR=192.168.1.50   # your tuner's IP
ffmpeg -nostdin -reconnect 1 -reconnect_streamed 1 -reconnect_delay_max 10 \
  -i "http://$HDHR:5004/auto/v7.1" \
  -map '0:v:0?' -map '0:a?' -c copy \
  -f segment -segment_time 300 -reset_timestamps 1 -strftime 1 \
  denver7_%Y%m%d_%H%M%S.ts
```

Captions: broadcast TS carries EIA-608/708 inside the video, so the existing extraction works:

```bash
ffmpeg -nostdin -loglevel error -f lavfi -i "movie=<file>[out+subcc]" -map 0:s -f srt out.srt
```

Over the air there is no ad slate, so ads and promos appear in the recording.

### Using it with `record.sh --url`

`record.sh --url <URL>` is built for an HLS master playlist. It probes the URL with `ffprobe` (`record.sh` around line 2335) and then segments with one `ffmpeg` per segment. A `http://<ip>:5004/auto/v7.1` URL is a continuous TS, not a playlist, so these are **UNTESTED** and may need `record.sh` changes (which belong to the "continuous" lane, not this one):

- The `ffprobe` probe might succeed on a TS URL, but the later steps that parse HLS variants and refresh playlists may not apply.
- Each per-segment `ffmpeg` would reopen the tuner URL, which is fine on a 2+ tuner device but briefly drops a few seconds between segments.

Until that is tested with a real tuner, use the plain `ffmpeg` command above. To make `record.sh` handle it, expose the tuner as a small HLS playlist first: `ffmpeg -i http://$HDHR:5004/auto/v7.1 -c copy -f hls -hls_time 6 -hls_list_size 10 -hls_flags delete_segments /tmp/hdhr/index.m3u8`, then point `--url` at a local HTTP server serving that directory. This is also untested.

## Antenna basics (Denver metro)

- All five stations transmit from Lookout Mountain, west of the city, so aim a directional antenna west toward Golden/Lookout Mountain (roughly west-southwest from central Denver) rather than hunting for each station. One aim covers everything.
- Mixed VHF and UHF matters here: KMGH is RF 7 and KUSA is RF 9 (VHF-high) while KDVR/KWGN/KCNC are UHF (35/36). Pick an antenna rated for both, not UHF-only.
- Higher is better; a rooftop or attic mount beats a window. A window facing west is the fallback, away from metal and large appliances. These are general rules of thumb, not measured for your address.
- Terrain, buildings and distance from the mountain change this. Check your own address at RabbitEars or the FCC's DTV reception map for predicted signal strength, then confirm with the tuner's signal quality readout.
- Use short, good coax and run the tuner by Ethernet, not Wi-Fi, for a 5-hour capture.
- ATSC 1.0 UHF 35/36 and VHF 7/9 are all separate transmissions, so one weak channel does not mean the antenna is bad. Check each.

## Costs (one-off, USD, list prices)

| Item | Cost |
| --- | --- |
| HDHomeRun FLEX DUO | $109.99 |
| HDHomeRun FLEX QUATRO (4 tuners) | $149.99 |
| HDHomeRun FLEX 4K | $199.99 |
| VHF/UHF directional antenna | about $30-120 (estimate, not researched) |
| Coax, mast or mount | about $20-50 (estimate, not researched) |

No subscription is needed for raw `:5004` streams. The SiliconDust DVR service is optional and not needed here.

## LAN check (2026-12-04)

Run read-only from the capture workstation:

- `dns-sd -B _hdhomerun._tcp` for 5 s: no output, so no device announced itself.
- `curl -m 3 http://hdhomerun.local/discover.json`: failed with `curl: (28) Resolving timed out after 3003 milliseconds`.

**No HDHomeRun was found on this LAN.** (SiliconDust's `_hdhomerun._tcp` Bonjour service is not guaranteed on every model, and the Mac may be on a different network from where a device would be; this does not prove none exists. If you have one, find its IP on the router and try `http://<ip>/discover.json`.)

## Sources

- [RabbitEars Denver market](https://rabbitears.info/market.php?mktid=25)
- [HDHomeRun HTTP development guide](https://info.hdhomerun.com/info/http_api)
- [Nexstar Denver NextGen TV launch](https://www.businesswire.com/news/home/20201223005208/en/Nexstar-Media-Group-Launches-NEXTGEN-TV-in-Denver-Marking-the-Company%E2%80%99s-12th-Market-and-22nd-Station-to-Rollout-ATSC-3.0-in-2020)
- [Cord Cutters News: HDHomeRun DRM support](https://cordcuttersnews.com/hdhomerun-adds-drm-support-to-its-ota-atsc-3-0-nextgen-tv-box-in-partnership-with-freecast/?amp=1)
- [SiliconDust forum: 3.0 DRM fallback](https://forum.silicondust.com/forum/viewtopic.php?p=397479)
- [SiliconDust shop](https://shop.silicondust.com/shop/product-category/atsc)
