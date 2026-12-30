# Kindred

A privacy-first matchmaking app for people who want a serious, intentional path to starting a family. Built with Expo (React Native) and Supabase.

## Tech Stack

- **Frontend**: Expo SDK 54, React Native 0.81, Expo Router v6
- **Backend**: Supabase (Postgres, Auth, Realtime, Storage, Edge Functions)
- **State**: Zustand
- **Subscriptions**: RevenueCat (react-native-purchases)
- **Push Notifications**: Expo Push Notifications via Supabase Edge Function
- **Build**: EAS Build (project ID: `fce2b773-0301-42e6-b357-326c45e7f910`)

## Getting Started

### Prerequisites

- Node.js 18+
- Expo CLI: `npm install -g expo-cli`
- EAS CLI: `npm install -g eas-cli`
- A Supabase project
- A RevenueCat account

### Install

```bash
npm install
```

### Environment

Create a `.env` file at the project root:

```
EXPO_PUBLIC_SUPABASE_URL=https://your-project.supabase.co
EXPO_PUBLIC_SUPABASE_ANON_KEY=your-anon-key
```

### Run locally

```bash
# Start Expo dev server
npm start

# Android
npm run android

# iOS
npm run ios
```

## Project Structure

```
app/
  (onboarding)/     # Welcome, sign-up, 8-step onboarding flow
  (tabs)/           # Main tab screens: browse, interest, threads, profile
  (screens)/        # Stack screens: chat, profile detail, settings, etc.
  _layout.tsx       # Root layout, auth gate, push notification setup
components/         # Shared UI components
constants/          # Design tokens (NM), static data
hooks/              # Custom hooks
lib/                # Supabase client, helpers
store/              # Zustand stores
supabase/
  functions/        # Edge Functions (send-user-notification, etc.)
  schema.sql        # Tables, RLS, triggers (see Database for setup order)
types/
  database.ts       # TypeScript types matching DB schema
```

## Key Flows

### Onboarding

8-step flow that accumulates data in `onboardingStore` and writes atomically to Supabase on the final step. Steps: basics, location, identity, intentions, lifestyle, prompts, photos, review.

### Browsing & Matching

Users browse profiles filtered by their preferences. Liking a profile sends a like via `supabase.from('likes').upsert(...)` and fires a push notification. Mutual likes create a match and open a thread.

### Messaging

Threads are listed in the Threads tab. Messages are sent and received via Supabase Realtime. Unread counts are batched in a single query.

### Subscriptions

RevenueCat manages premium tiers. `subscriptionStore` exposes `isPremium` and purchase methods. Paywall is shown via `premiumSheetStore`.

### Push Notifications

All notifications go through the `send-user-notification` Edge Function, which checks that the two users are connected (a like or a match), writes the text itself, and checks per-user preferences before sending to Expo Push API.

## Database

**New project:** run these in the Supabase SQL editor, in this order. All are safe to re-run.

1. `supabase/schema.sql`
2. `supabase/ranking.sql`
3. `supabase/migrations/add_location_to_profiles.sql`
4. `supabase/migrations/delete_my_account_rpc.sql`
5. `supabase/migrations/storage_profile_photos_rls.sql`
6. `supabase/migrations/privacy_hardening.sql` (always last)

Then deploy the `send-user-notification` function (see Edge Functions).

Skip `add_blocked_users.sql`, `add_notification_prefs.sql`, `add_profile_photo_urls.sql` and `add_prompts_column.sql`: `schema.sql` already covers them. `setup_cron_jobs.sql` is optional and has placeholders to fill in first.

**Existing project:** roll out the privacy hardening in this order. Try it on a Supabase branch or a test project first.

1. Deploy the `send-user-notification` function. It still accepts requests from older app versions.
2. Review the current access policies, and drop any that are not in this repo's SQL files and not needed:

   ```sql
   select schemaname, tablename, policyname, permissive, roles, cmd, qual, with_check
   from pg_policies
   where (schemaname = 'public' and tablename in ('profiles', 'likes', 'matches', 'threads', 'messages',
          'reports', 'blocked_users', 'ratings', 'profile_views', 'browse_passes'))
      or (schemaname = 'storage' and tablename = 'objects')
   order by schemaname, tablename, policyname;
   ```

3. Run `supabase/migrations/privacy_hardening.sql`. If it finds an unknown policy on a core table, it names it and changes nothing. Medical files become private, so older app versions can no longer open shared documents.
4. Release the app update.

`privacy_hardening.sql` lists the `profiles` columns the app may write. Add any new client-written column to that list.

Key tables: `profiles`, `matches`, `threads`, `messages`, `likes`, `reports`, `ratings`

## Building for Production

```bash
# Build for Android
eas build --platform android --profile production

# Build for iOS
eas build --platform ios --profile production

# Submit to stores
eas submit --platform android
eas submit --platform ios
```

## Edge Functions

Deploy all Edge Functions:

```bash
supabase functions deploy send-user-notification
```

Required environment variables in Supabase dashboard:
- `SUPABASE_URL`
- `SUPABASE_ANON_KEY`
- `SUPABASE_SERVICE_ROLE_KEY`

## Type Checking

```bash
npm run typecheck
```

## Owner

Built by Kit — mailto:kitpimentel@outlook.com
