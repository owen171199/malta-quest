# Malta Quest — V0.1

A mobile-first GPS treasure hunt for Tarxien Scout Group.

## Setup

1. GitHub repository Settings → Pages → Build and deployment → Deploy from a branch → main / (root) → Save.
2. Supabase Authentication → Sign In / Providers: enable Anonymous sign-ins and Email/password.
3. Supabase Authentication → URL Configuration: set Site URL to https://owen171199.github.io/malta-quest/ and add that exact URL to Redirect URLs. Keep email confirmation enabled. Configure custom SMTP before inviting additional leaders if delivery limits matter.
4. Sign up as the approved leader using your personal email address. The private leaders allowlist is managed by the database administrator. Do not commit credentials.
5. Create a test quest, add a checkpoint near your current location, and join from a separate browser/device. Start the quest, test GPS unlock, score submission, photo review, end, publishing and CSV export.

## Implementation
- HTML/CSS/JavaScript, Supabase Auth/PostgreSQL and Leaflet/OpenStreetMap.
- Participant sessions use anonymous Auth; clearing browser data or signing out can lose access to a team.
- Quest state is authoritative on the server. Scores and answers are isolated in a private schema. GPS data supplied by browsers can be spoofed; the app is not an anti-cheat guarantee.
- Standings are polled every five seconds for players and ten seconds on relevant leader tabs. No real-time subscription yet.
- Photos are compressed JPEGs stored privately in the database with a 450,000-character limit; migrate to private object storage for larger events. Do not collect unnecessary identifiable photographs.
- Service worker caches same-origin application shell, not gameplay data; active play requires connectivity.
- No fixed checkpoint count; hosting quotas and device performance still apply.
- Leader accounts require a confirmed email and a private allowlist entry. Each leader manages their own quests.
- No speed-based scoring; ties use hard then medium challenges completed, otherwise joint rank.
- This is a development build. Test before using at a live event.

Database schema: supabase/schema.sql (already applied to the live Malta Quest project; do not re-run there).
