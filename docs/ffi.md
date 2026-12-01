# The surface between Rust and Dart

Every command, event and type that crosses between Rust and Dart is described once, in Rust. The Dart side of it is generated and committed:

| Rust | Dart |
| --- | --- |
| The types of `native/meteor-dto/src` | Models with `fromJson` and `toJson` in `lib/models/generated/*.g.dart` |
| The table in `native/hub/src/ffi/commands/table.rs` | A method per command in `lib/services/native/generated/<domain>.g.dart`, parts of `hub.dart` |
| The `events!` lists in `native/meteor-matrix/src/accounts/events.rs` and `native/hub/src/ffi/events.rs` | A stream per event in `lib/services/native/generated/events.g.dart`, and the name of each in `event_names.g.dart` |

```sh
just ffi-gen    # rewrite and format the generated Dart
```

`native/meteor-dart-gen` reads the Rust source with `syn`, so the app's build neither runs nor links it, and `#[derive(Dart)]` of `meteor-dto` only makes `#[dart(...)]` legal. The Rust tests fail when what is committed is no longer what the generator writes (`meteor-dart-gen/tests/checked_in.rs`), so a change of a field, a command or an event without `just ffi-gen` does not pass the gate, and neither does a generated file edited by hand. The comparison is of tokens, a string or a comment being one as it is written, and ignores only what `dart format` changes: the white space between them and the comma before a closing bracket. So it needs no Dart.

Never edit a `*.g.dart` file. Doc comments come from Rust.

## Adding a command

1. Give it an argument struct in `native/meteor-dto/src/commands/<domain>.rs`, with `#[serde(rename_all = "camelCase", deny_unknown_fields)]`, unless one of the shared ones fits (`RoomArgs`, `UserArgs`, `RoomEventArgs`, `RoomOrThreadArgs` and the like). A command that reads nothing takes none. A variant without fields of a tagged enum is written `Name {}`: of a bare `Name` serde reads the tag and passes over what is beside it. A test reads made-up arguments of every command with a key nothing knows in each of their objects, so an argument that slips through fails there.
2. Write its handler in `native/hub/src/ffi/commands/<domain>.rs`: `pub(super) async fn name(call: Call<'_>, args: Args) -> HubResult<Answer>`. `call.account()?` is the account it was issued for and `call.session()?` its running session.
3. List it in `table.rs`, in the block of its domain: `name(Args) -> Answer;`. The table checks the handler against both types when it compiles. Its doc comment becomes that of the Dart method.
4. `just ffi-gen`. `Hub.name(...)` is there, with a parameter per field of the arguments.

What a command says before its line in the table:

| Attribute | Meaning |
| --- | --- |
| `#[releases]` | It lets go of something an account holds, so it is done once the account has ended. |
| `#[ends_with_its_page]` | It retries for as long as the server fails; a hot restart ends it, and its Dart method takes a `CommandCancellation`. |
| `#[writes_push_rules]` | It takes its turn among the account's writes of its push rules when it is issued. |
| `#[in_desktop_order]` | It changes what the Linux desktop shows and takes its turn among everything that does when it is issued (`native/hub/src/ffi/desktop`). |
| `#[payload]` | It reads the byte payload, which every other command refuses. `#[dart(payload = "bytes")]` names the parameter, `"bytes?"` for an optional one. |
| `#[app]`, `#[share]` | It belongs to no account and goes to `Hub` alone, or to `ShareHub`. |
| `#[headless]` | Only `meteor-headless` issues it; Dart gets no method. |
| `#[dart(name = "..")]` | The method's name, otherwise the command's in camelCase. |
| `#[dart(positional(a, b))]` | These fields are positional parameters, in this order; the others are named. |
| `#[dart(rename(a = ".."), default(a = ".."), omit(a))]` | For this command alone: another name or default for a parameter, or a field Dart never sends. |
| `#[dart(nullable_answer)]`, `#[dart(unmodifiable)]` | The answer may be nothing; the list it answers with cannot be changed. |
| `#[dart(assert = "..")]` | A check the method starts with. |

A command whose Dart shape is not that of its arguments keeps a generated method under another name and a hand-written one over it in `hub.dart`, as `setRoomFavouriteOrders` over `setRoomFavouriteOrderList`.

## Adding an event

Add a variant to `AccountEvent` or `AppEvent`: `Name(Payload) = "wire_name",`. After `just ffi-gen`, `HubEvents.name` is its stream. `#[dart(name = "..")]` renames the stream, `#[dart(unmodifiable)]` wraps a list, and `#[dart(manual)]` leaves the stream to `hub.dart`, for an event Dart reads another way. Such a stream, and whatever else hears an event by its name, takes the name from the generated `HubEventNames`: a test fails on the name of an event or of a command written out anywhere in `lib` by hand, which nothing would hold to Rust. Describe the event in `native/headless/PROTOCOL.md` as well, which a test holds the lists to.

## Adding or changing a type

Change the Rust type and run `just ffi-gen`. A type is generated once a command, an event or another generated type names it; `#[dart(root)]` asks for one that only hand-written Dart decodes. serde's attributes are followed as they are: `rename`, `rename_all`, `tag` (a sealed class), `flatten`, `default`, `skip` and `skip_serializing_if`, as well as `into` and `from` naming the tuple of a struct's fields (a list) and an enum without `tag` whose variants each wrap one value (a sealed class read from an object with one key). A type has `fromJson` if Rust serializes it and `toJson` if Rust deserializes it.

With `#[derive(Dart)]`, a type says more with `#[dart(...)]`:

| On | Hint | Meaning |
| --- | --- | --- |
| type | `name = ".."` | Its name in Dart, otherwise the Rust name without `Data`. |
| type | `copy_with`, `equality`, `to_json` | Also write `copyWith`, `==` with `hashCode`, or `toJson`. |
| type | `constants(none = "..")` | A `static const`. |
| type | `with = "Mixin@models/file.dart"` | Mix in hand-written members, for what an extension cannot be, like `toString`. |
| enum | `unknown = "Variant"` | A name this build does not know reads as this variant. Without it, an unknown name throws: Rust knows every name it sends. |
| tagged enum | `prefix = ".."` | What the names of its variants' classes start with. |
| field | `name = ".."`, `default = ".."`, `positional` | Its name, the default of its constructor parameter, or a positional parameter. |
| field | `reads_as = "DateTime"` or `"Duration"` | Milliseconds read as that. |
| field | `lenient` | A missing value, or a name of an enum this build does not know, reads as the default or `null`. |
| field | `loose` | For a `bool` with a default and an optional list: a value of another type reads as a missing one does, rather than throwing. |
| field | `unknown = "Variant"` | A name of its enum this build does not know reads as this variant. A missing name, or what is no name, still throws. |
| field | `skip_if_null` | Left out when `null` rather than sent as `null`. |
| field | `skip` | Dart has no use for it. |
| variant | `name = ".."`, `skip` | Its name, or a variant Dart is not to tell apart. |
| type | `external = "models/file.dart"` | Dart writes the class by hand in that file, with `fromJson` and, if it is sent, `toJson`. |

What a model does beyond holding its fields is an extension next to it in `lib/models`, which also exports the generated type, so `import 'package:meteor/models/room_summary.dart'` gives both.

`external` is for the types Dart reads in another shape than Rust sends, such as `MessageContent` and `MessagePreview`. Prefer changing either side so that the type can be generated.

As nothing generates them, the two sides are held to the same committed samples, in `native/meteor-dto/src/fixtures`:

- `contract_from_rust.json` is what Rust sends of each external type: every variant with every field set, and again with what may be left out left out. `meteor-dto/src/contract_tests.rs` writes it, from values serde read and wrote. `test/models/ffi_contract_test.dart` reads every sample with the hand-written `fromJson` and fails on a key it does not read, on one it asks for that Rust never sends, and on a variant that reads as the fallback for an unknown one.
- `contract_from_dart.json` is what the hand-written `toJson` of the types Rust reads sends. The Dart test writes it and the Rust test reads every sample.

So after changing an external type on either side, write the samples anew and see that the other side still reads them:

```sh
UPDATE_FFI_CONTRACT=1 cargo nextest run -p meteor-dto contract_tests
UPDATE_FFI_CONTRACT=1 flutter test test/models/ffi_contract_test.dart
```

A new external type fails the Rust test until it has samples, and the Dart test until it has a reader.

`cargo run -p meteor-dart-gen -- --all DIR` writes every type into `DIR`, the external ones as well, to see what the generator makes of them.
