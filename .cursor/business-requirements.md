Core MVP Features

## User Sign Up / Sign In

- Users can register and log in via Supabase Auth (email/password).
- Option to enter a referral email/code during sign-up.
- User profile stores referral source, point balance, and tier status.

## Coffee Purchase

- Products and checkout handled through WooCommerce.
- Members receive bulk discounts based on quantity.
- Order data is synced to Supabase for point/commission tracking.

## Referral via Email

- Each member gets a unique referral link.
- Members can send referral invites via email.
- Referrals are tracked at sign-up and linked to the referring member.

## Pointback System

- 25 points awarded for each coffee bag purchased.
- Points are added to user profile in Supabase.
- Points count toward commission and tier unlock.

## Referral Commission Structure

- Level 1: 5% of purchases from direct referrals.
- Level 2: 10% from referrals of referrals.
- Unlock Level 2 by:
- Referring 12 people AND
- Accumulating 1,200 points.

## User Dashboard

- View order history.
- See total points and commissions earned.
- Display referral tree or list.
- Show current tier status and progress toward next level.