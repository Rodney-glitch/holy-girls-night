# Holy Girls' Night

A live, Kahoot-style party game for a PJ party with the Bible study girls. Guests join on their phones with a room code (or QR code), and the host runs the game from a laptop or TV.

**Play:** https://rodney-glitch.github.io/holy-girls-night/

## How it works
- `index.html`: the whole web app (home, host screen, player screen, question editor). Hosted free on GitHub Pages.
- `supabase/schema.sql`: the live game backend (rooms, players, votes, question bank) as Postgres functions in Supabase. Everything is prefixed `hgn_`.
- `supabase/default-games.json`: the original 17 games / 224 questions. "Restore party defaults" in the editor reloads them.

## Host checklist
1. Open the site → **Edit questions** → set your admin PIN (first time only).
2. Add, edit, reorder or delete games and questions. Save each game.
3. On party night: **Start a party room** on the big screen, enter the PIN, pick games and the timer, wait for everyone to join, press **Start game**.

## Question types
- **Poll**: no right answer, the group's votes are shown.
- **Trivia**: one right answer, 500–1000 points depending on speed, with a leaderboard.
- **Open answer**: guests type; answers appear anonymously.
- **Award**: guests vote for someone in the room.

Games marked "secret card" (charades, taboo) show the note privately to the host until results.

## Host guide
Send the host this link: https://rodney-glitch.github.io/holy-girls-night/#guide. It explains how to run the night and what every game is. Each game also opens with a "How to play" screen; edit that text in **Edit questions**.

## How dropouts are handled
- A guest with a weak connection or a sleeping phone stays in the game with her score and shows **💤** on the host screen. The game waits for everyone; the host can press **Show results** at any time.
- She carries on when the page reconnects. If she lost the page, she joins again with the same nickname (after about 20 seconds) and gets her spot back.
- Only **Leave** (or the host's × in the lobby) removes a guest.
- If the connection drops, the page shows "Reconnecting…" and keeps trying.
- Open pages check `version.json` and reload themselves when a new version is published. Bump `APP_VERSION` in `index.html` and `version.json` together on each release.
