# Lyn Studio (`/_lyn/studio`)

`lyne dev`, then http://127.0.0.1:8080/_lyn/studio: pages, routes and functions, a form to call functions, the database with an SQL field, jobs, recent requests with their times, signing in as a test user, and a page generated from a table.

It is for development on this computer only. Production has none. It refuses other computers, requests through a proxy, other host names than `localhost` and `127.0.0.1`, and calls from other sites' pages. From elsewhere, use a tunnel:

```bash
ssh -L 8080:127.0.0.1:8080 yourserver
```
