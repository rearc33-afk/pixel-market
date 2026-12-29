# Pixel Market

A simulated stock market with pretend money and a pixel look.

- **GitHub Pages** shows the site, which is the `docs` folder.
- **Supabase** stores accounts, money and chat, and enforces every rule. That is `supabase/setup.sql`.

## Set it up

### 1. Database

1. Make a free account at [supabase.com](https://supabase.com) and create a project. Keep the **Data API** turned on.
2. Open **SQL Editor**, paste in all of `supabase/setup.sql`, and press **Run**. If it warns that the script deletes things, that's fine: those lines only run later, for things like logging out.
3. The result shows your **owner code**. Save it somewhere private.

### 2. Connect the site

Put two values from Supabase into `docs/config.js`:

- `SUPABASE_URL`: the project URL, like `https://abcd.supabase.co`
- `SUPABASE_KEY`: the **publishable** key, which starts with `sb_publishable_`

Both are safe for anyone to see. **Never** put a *secret* or *service_role* key there.

### 3. Turn on GitHub Pages

In the repository: **Settings > Pages > Deploy from a branch**, pick `main` and `/docs`, then **Save**. On a free GitHub account the repository has to be public. The site's address appears there after a minute or two.

### 4. Become the owner

Open the site and create an account with your owner code in the Code box. The first account to use it becomes the owner and gets the **Run market** page. Do this before sharing the link.

## The rules

- Joining gives $1,000. That is the only time money is created. The **Run market** page checks that the total adds up.
- Money spent on shares goes into that company's cash. Selling takes it back out.
- Buying raises the price and selling lowers it. If everyone sold, they would be paid exactly the cash the company has.
- Bonds pay 5% of what you invested every 3 hours, stocks every 4 hours, index funds never. Payouts come from the company's cash.
- The payout clock starts with the first investor. Money added later must sit through one full round before it earns.
- If the cash can't cover a payout, what is left is shared out and the company goes broke.
- Sent money arrives right away. If the owner disapproves, it goes back. If it was already spent, it is returned from the next cash that player gets.

## Good to know

- Emails are not checked by sending a message, so someone could make up addresses. Set a **join code** on the Run market page to control who gets in.
- Supabase pauses free projects that nobody uses for about a week. Open the project on supabase.com to wake it. Missed payouts are caught up on the next visit.
- Forgot the owner password? Use Create account again with the same email, any player name, a new password and the owner code. Your money stays.
- Lost the owner code? Run `select value from market.settings where key = 'owner_code'` in the SQL Editor.
- To update the rules later, run the new `setup.sql`. Accounts and money are kept.

`npm install` then `npm test` runs the tests. The fonts are Press Start 2P and VT323, under the SIL Open Font License.
