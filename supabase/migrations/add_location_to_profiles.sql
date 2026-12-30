-- Add GPS coordinates to profiles for radius-based browse filtering.
alter table profiles add column if not exists latitude  float8;
alter table profiles add column if not exists longitude float8;
