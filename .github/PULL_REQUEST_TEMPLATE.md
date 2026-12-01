## What and why

<!-- One or two sentences on what changes and the reason. Subtle
     decisions belong here, not only in the diff. -->

Fixes #

## How it was tested

<!-- terraform test only, or a real apply? On which cloud and setup
     options (ducklake_storage, postgres_mode, network_mode)? -->

## Checklist

- [ ] `terraform fmt`, `terraform validate` and `terraform test` pass for every stack I touched
- [ ] New behaviour is covered by a `run` block in the stack's tests
- [ ] README and `terraform.tfvars.example` are updated where variables or behaviour changed
- [ ] The other clouds get the same change, or I explain above why not
- [ ] No secrets, state files or real IP addresses are included

By opening this pull request, I license my contribution under the Apache License 2.0, the same license as the project.
