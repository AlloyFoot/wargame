# Grid Wars

A daily-AP grid battle game for a small group. 15×15 board, 3 HP, 2 starting AP, +1 AP twice a day on weekdays, at 7:25 AM and 4 PM Eastern (none on weekends).

- `index.html`: the whole website (host it on GitHub Pages)
- `supabase/schema.sql`: the database and all the game rules (runs on Supabase, free)

## Setup (about 15 minutes)

### 1. Supabase (the backend)
1. Go to https://supabase.com, sign in with GitHub, and create a **New project**.
2. **Authentication → Sign In / Providers → Email**: turn **OFF** "Confirm email". Players sign up with a username, and the app turns it into a fake email address, so a confirmation email would never arrive.
3. **Database → Extensions**: turn on **pg_cron**.
4. **SQL Editor → New query**: paste all of `supabase/schema.sql` and click **Run**.
5. **Project Settings → API**: copy the **Project URL** and the **anon public** key.

### 2. Website
1. Open `index.html` and paste those two values into `SUPABASE_URL` and `SUPABASE_ANON_KEY` near the top of the script. The anon key is safe to make public, because the rules are enforced in the database.
2. Make a new GitHub repo, upload `index.html` (and the rest of the files), then go to **Settings → Pages → Deploy from branch → main / root**.
3. Your game will be at `https://<your-username>.github.io/<repo-name>/`.

### 3. Running the game
1. Register your own account on the site, then in the Supabase SQL Editor run:
   `update players set is_admin = true where name = 'Ved';`
2. Send everyone the link and have them register: a username, a password, and an icon (an emoji or a picture).
3. When everyone's in, refresh and click **Start game** in the Admin panel. That randomizes positions and gives everyone 3 HP and 2 AP.

## Rules as coded
| Action | Cost |
|---|---|
| Move 1 tile (up, down, left or right; no shared tiles; the edge is a wall) | 1 AP |
| Attack a player in range (1 damage) | 1 AP |
| Give AP to a player in range | 1 AP per AP given |
| **Kill bounty:** eliminating a player gives you +1 AP | +1 AP |
| Heal another player in range (+1 HP, max 3) | 2 AP |
| +1 range | 2 AP |
| Revive a dead player (you must be in range of where they died) | 8 AP |

- **Range:** range 2 is a 5×5 square plus the middle tile of each side of the 7×7. Each upgrade grows both shapes by 1.
- **What players see:** HP, position and range are public. AP is visible only to its owner. Attacks are anonymous, but deaths announce the killer.
- **Revived players:** come back with 1 HP, 0 AP and their old range, on a free tile next to the reviver.
- **Jury:** dead players vote for one living player each day and can change the vote until 4 PM. If only 1 vote is cast that day, that pick gets +1 AP. If 2 or more votes are cast, anyone with 2 or more votes gets +1 AP. It's based on votes cast, not the number of jurors.
- **Payouts:** Monday–Friday at 7:25 AM ET (+1 AP) and 4 PM ET (+1 AP, and jury votes are counted). No payouts on Saturday or Sunday. The server checks every 5 minutes, and daylight saving is handled automatically. The first payout after you start the game is the next one on the clock.
- **Winning:** the last player alive wins.

## Admin panel
- **Force payout:** runs the payout immediately, in case the scheduler is ever late.
- **Edit a player:** change their HP, AP, range, position or alive status. Every edit posts a public "Admin edited X" notice so nothing is secret.
- **Back to lobby:** reopens registration. Clicking **Start game** again re-rolls the whole board.

To change the starting AP or board size, run this in SQL Editor before you start the game:
`update game set start_ap = 2, size = 11;`

## Test runs
1. In the Admin panel, click **🤖 Add 3 bots** (as many times as you like), then **🧪 Start test run**.
2. Use **Playing as** to switch between yourself and any bot. Move, attack, give AP, revive and vote as them, to try out deaths, the jury and revives.
3. Click **End test** when you're done. It deletes the bots, wipes the feed and votes, and returns to the lobby. Real accounts stay.

A purple "TEST RUN" banner shows for everyone during a test. You can only control bots, never real players.

## Updating the database
After pulling a new version, paste the whole `supabase/schema.sql` into the SQL Editor and run it again. It's safe to re-run: it keeps your players and the game.
