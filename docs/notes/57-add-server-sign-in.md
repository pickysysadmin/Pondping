# A sign-in stays with the server it was typed for (#96)

Six findings of audit 4 in Add Server, Subscribe and Import from Account.

## Decisions

- **A pasted link to another origin clears the sign-in** (F-0198467eaf). It
  used to change only the address, so the next test sent one server's password
  to whichever server the link named. The fields are in one value,
  `AddServerForm`, so the rule can be tested. A sign-in typed before any
  address is cleared too: the link's server isn't one the reader typed it for.
  Editing the address by hand keeps it, because that's the reader's own doing.
- **The fields and Paste are disabled during a test or an add**
  (F-b80b65c997, X-4782159459), and a result for other fields is thrown away.
- **A link to a server that's already added goes on to Subscribe**
  (F-7f76aeb985), as it does when a link is opened.
- **Adding a server again without a sign-in keeps the stored one.** It used to
  erase it without saying so. Removing the server is how to drop a sign-in.
  Adding it again with a new sign-in still replaces the old one.
- **Cancel cancels** (F-84908525a8). The three sheets keep their task and
  cancel it on Cancel and when the sheet closes. `SubscriptionManager` checks
  just before its first write, and past that it finishes, so nothing is left
  half saved. A cancelled import keeps the topics it had already added.
- **Subscribing to a topic that's already there doesn't rename it**
  (X-91f6a6d93a). A link's name applies only to a topic it adds. Since #127 the store does this
  (`addSubscription`'s `displayName`), for the account import too.

## Tests

`AddServerFormTests`, and the tests named after the findings in
`SubscriptionManagerTests`.
