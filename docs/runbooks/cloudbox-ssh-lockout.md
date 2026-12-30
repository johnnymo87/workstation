# Runbook: locked out of cloudbox over SSH

Try this first, on the Mac: `gcloud auth application-default login`, then
`ssh cloudbox true`. If a mosh tab is frozen but SSH works, you are not locked
out: close the tab and reconnect.

The full runbook is in the private notes repo (a 404 means the browser is not
signed in to a GitHub account with access):

https://github.com/johnnymo87/workstation-notes/blob/main/docs/runbooks/cloudbox-ssh-lockout.md
