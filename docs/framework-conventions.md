# Framework conventions

Use these conventions when working on Phoenix, Elixir, Ecto, HEEx and Ash
code. The [contributor guide](../CONTRIBUTING.md#accounting-and-authorization-rules)
describes Backfill's tenant isolation, ledger and authorization requirements.

<!-- usage-rules-start -->
<!-- phoenix:elixir-start -->
## Elixir guidelines

- Elixir lists **do not support index based access via the access syntax**

  **Never do this (invalid)**:

      i = 0
      mylist = ["blue", "green"]
      mylist[i]

  Instead, **always** use `Enum.at`, pattern matching, or `List` for index based list access, ie:

      i = 0
      mylist = ["blue", "green"]
      Enum.at(mylist, i)

- Elixir variables are immutable, but can be rebound, so for block expressions like `if`, `case`, `cond`, etc
  you *must* bind the result of the expression to a variable if you want to use it and you CANNOT rebind the result inside the expression, ie:

      # INVALID: we are rebinding inside the `if` and the result never gets assigned
      if connected?(socket) do
        socket = assign(socket, :val, val)
      end

      # VALID: we rebind the result of the `if` to a new variable
      socket =
        if connected?(socket) do
          assign(socket, :val, val)
        end

- **Never** nest multiple modules in the same file as it can cause cyclic dependencies and compilation errors
- **Never** use map access syntax (`changeset[:field]`) on structs as they do not implement the Access behaviour by default. For regular structs, you **must** access the fields directly, such as `my_struct.field` or use higher level APIs that are available on the struct if they exist, `Ecto.Changeset.get_field/2` for changesets
- Elixir's standard library has everything necessary for date and time manipulation. Familiarize yourself with the common `Time`, `Date`, `DateTime`, and `Calendar` interfaces by accessing their documentation as necessary. **Never** install additional dependencies unless asked or for date/time parsing (which you can use the `date_time_parser` package)
- Don't use `String.to_atom/1` on user input (memory leak risk)
- Predicate function names should not start with `is_` and should end in a question mark. Names like `is_thing` should be reserved for guards
- Elixir's builtin OTP primitives like `DynamicSupervisor` and `Registry`, require names in the child spec, such as `{DynamicSupervisor, name: MyApp.MyDynamicSup}`, then you can use `DynamicSupervisor.start_child(MyApp.MyDynamicSup, child_spec)`
- Use `Task.async_stream(collection, callback, options)` for concurrent enumeration with back-pressure. The majority of times you will want to pass `timeout: :infinity` as option

## Mix guidelines

- Read the docs and options before using tasks (by using `mix help task_name`)
- To debug test failures, run tests in a specific file with `mix test test/my_test.exs` or run all previously failed tests with `mix test --failed`
- `mix deps.clean --all` is **almost never needed**. **Avoid** using it unless you have good reason
<!-- phoenix:elixir-end -->
<!-- phoenix:phoenix-start -->
## Phoenix guidelines

- Remember Phoenix router `scope` blocks include an optional alias which is prefixed for all routes within the scope. **Always** be mindful of this when creating routes within a scope to avoid duplicate module prefixes.

- You **never** need to create your own `alias` for route definitions! The `scope` provides the alias, ie:

      scope "/admin", AppWeb.Admin do
        pipe_through :browser

        live "/users", UserLive, :index
      end

  the UserLive route would point to the `AppWeb.Admin.UserLive` module

- `Phoenix.View` no longer is needed or included with Phoenix, don't use it
<!-- phoenix:phoenix-end -->
<!-- phoenix:ecto-start -->
## Ecto Guidelines

- **Always** preload Ecto associations in queries when they'll be accessed in templates, ie a message that needs to reference the `message.user.email`
- Remember `import Ecto.Query` and other supporting modules when you write `seeds.exs`
- `Ecto.Schema` fields always use the `:string` type, even for `:text`, columns, ie: `field :name, :string`
- `Ecto.Changeset.validate_number/2` **DOES NOT SUPPORT the `:allow_nil` option**. By default, Ecto validations only run if a change for the given field exists and the change value is not nil, so such as option is never needed
- You **must** use `Ecto.Changeset.get_field(changeset, :field)` to access changeset fields
- Fields which are set programmatically, such as `user_id`, must not be listed in `cast` calls or similar for security purposes. Instead they must be explicitly set when creating the struct
- Use `Backfill.Repo.with_tenant/2` around raw tenant SQL and consume lazy
  `Repo.stream/2` results inside that transaction. When an Ash operation
  reuses an outer transaction, it skips its transaction-begin callback. Wrap a
  nested tenant switch in `Repo.with_tenant/2` so the caller's scope is restored.
<!-- phoenix:ecto-end -->
<!-- phoenix:html-start -->
## Phoenix HTML guidelines

- Phoenix templates **always** use `~H` or .html.heex files (known as HEEx), **never** use `~E`
- **Always** use the imported `Phoenix.Component.form/1` and `Phoenix.Component.inputs_for/1` function to build forms. **Never** use `Phoenix.HTML.form_for` or `Phoenix.HTML.inputs_for` as they are outdated
- When building forms **always** use the already imported `Phoenix.Component.to_form/2` (`assign(socket, form: to_form(...))` and `<.form for={@form} id="msg-form">`), then access those forms in the template via `@form[:field]`
- **Always** add unique DOM IDs to key elements (like forms, buttons, etc) when writing templates, these IDs can later be used in tests (`<.form for={@form} id="product-form">`)
- For "app wide" template imports, you can import/alias into the `my_app_web.ex`'s `html_helpers` block, so they will be available to all LiveViews, LiveComponent's, and all modules that do `use MyAppWeb, :html` (replace "my_app" by the actual app name)

- Elixir supports `if/else` but **does NOT support `if/else if` or `if/elsif`. **Never use `else if` or `elseif` in Elixir**, **always** use `cond` or `case` for multiple conditionals.

  **Never do this (invalid)**:

      <%= if condition do %>
        ...
      <% else if other_condition %>
        ...
      <% end %>

  Instead **always** do this:

      <%= cond do %>
        <% condition -> %>
          ...
        <% condition2 -> %>
          ...
        <% true -> %>
          ...
      <% end %>

- HEEx require special tag annotation if you want to insert literal curly's like `{` or `}`. If you want to show a textual code snippet on the page in a `<pre>` or `<code>` block you *must* annotate the parent tag with `phx-no-curly-interpolation`:

      <code phx-no-curly-interpolation>
        let obj = {key: "val"}
      </code>

  Within `phx-no-curly-interpolation` annotated tags, you can use `{` and `}` without escaping them, and dynamic Elixir expressions can still be used with `<%= ... %>` syntax

- HEEx class attrs support lists, but you must **always** use list `[...]` syntax. You can use the class list syntax to conditionally add classes, **always do this for multiple class values**:

      <a class={[
        "px-2 text-white",
        @some_flag && "py-5",
        if(@other_condition, do: "border-red-500", else: "border-blue-100"),
        ...
      ]}>Text</a>

  and **always** wrap `if`'s inside `{...}` expressions with parens, like done above (`if(@other_condition, do: "...", else: "...")`)

  and **never** do this, since it's invalid (note the missing `[` and `]`):

      <a class={
        "px-2 text-white",
        @some_flag && "py-5"
      }> ...
      => Raises compile syntax error on invalid HEEx attr syntax

- **Never** use `<% Enum.each %>` or non-for comprehensions for generating template content, instead **always** use `<%= for item <- @collection do %>`
- HEEx HTML comments use `<%!-- comment --%>`. **Always** use the HEEx HTML comment syntax for template comments (`<%!-- comment --%>`)
- HEEx allows interpolation via `{...}` and `<%= ... %>`, but the `<%= %>` **only** works within tag bodies. **Always** use the `{...}` syntax for interpolation within tag attributes, and for interpolation of values within tag bodies. **Always** interpolate block constructs (if, cond, case, for) within tag bodies using `<%= ... %>`.

  **Always** do this:

      <div id={@id}>
        {@my_assign}
        <%= if @some_block_condition do %>
          {@another_assign}
        <% end %>
      </div>

  and **Never** do this – the program will terminate with a syntax error:

      <%!-- THIS IS INVALID NEVER EVER DO THIS --%>
      <div id="<%= @invalid_interpolation %>">
        {if @invalid_block_construct do}
        {end}
      </div>
<!-- phoenix:html-end -->
<!-- phoenix:liveview-start -->
## Phoenix LiveView guidelines

- **Never** use the deprecated `live_redirect` and `live_patch` functions, instead **always** use the `<.link navigate={href}>` and  `<.link patch={href}>` in templates, and `push_navigate` and `push_patch` functions LiveViews
- **Avoid LiveComponent's** unless you have a strong, specific need for them
- LiveViews should be named like `AppWeb.WeatherLive`, with a `Live` suffix. When you go to add LiveView routes to the router, the default `:browser` scope is **already aliased** with the `AppWeb` module, so you can just do `live "/weather", WeatherLive`
- Remember anytime you use `phx-hook="MyHook"` and that js hook manages its own DOM, you **must** also set the `phx-update="ignore"` attribute
- **Never** write embedded `<script>` tags in HEEx. Instead always write your scripts and hooks in the `assets/js` directory and integrate them with the `assets/js/app.js` file

### LiveView streams

- **Always** use LiveView streams for collections for assigning regular lists to avoid memory ballooning and runtime termination with the following operations:
  - basic append of N items - `stream(socket, :messages, [new_msg])`
  - resetting stream with new items - `stream(socket, :messages, [new_msg], reset: true)` (e.g. for filtering items)
  - prepend to stream - `stream(socket, :messages, [new_msg], at: -1)`
  - deleting items - `stream_delete(socket, :messages, msg)`

- When using the `stream/3` interfaces in the LiveView, the LiveView template must 1) always set `phx-update="stream"` on the parent element, with a DOM id on the parent element like `id="messages"` and 2) consume the `@streams.stream_name` collection and use the id as the DOM id for each child. For a call like `stream(socket, :messages, [new_msg])` in the LiveView, the template would be:

      <div id="messages" phx-update="stream">
        <div :for={{id, msg} <- @streams.messages} id={id}>
          {msg.text}
        </div>
      </div>

- LiveView streams are *not* enumerable, so you cannot use `Enum.filter/2` or `Enum.reject/2` on them. Instead, if you want to filter, prune, or refresh a list of items on the UI, you **must refetch the data and re-stream the entire stream collection, passing reset: true**:

      def handle_event("filter", %{"filter" => filter}, socket) do
        # re-fetch the messages based on the filter
        messages = list_messages(filter)

        {:noreply,
        socket
        |> assign(:messages_empty?, messages == [])
        # reset the stream with the new messages
        |> stream(:messages, messages, reset: true)}
      end

- LiveView streams *do not support counting or empty states*. If you need to display a count, you must track it using a separate assign. For empty states, you can use Tailwind classes:

      <div id="tasks" phx-update="stream">
        <div class="hidden only:block">No tasks yet</div>
        <div :for={{id, task} <- @stream.tasks} id={id}>
          {task.name}
        </div>
      </div>

  The above only works if the empty state is the only HTML block alongside the stream for-comprehension.

- **Never** use the deprecated `phx-update="append"` or `phx-update="prepend"` for collections

### LiveView tests

- `Phoenix.LiveViewTest` module and `LazyHTML` (included) for making your assertions
- Form tests are driven by `Phoenix.LiveViewTest`'s `render_submit/2` and `render_change/2` functions
- Come up with a step-by-step test plan that splits major test cases into small, isolated files. You may start with simpler tests that verify content exists, gradually add interaction tests
- **Always reference the key element IDs you added in the LiveView templates in your tests** for `Phoenix.LiveViewTest` functions like `element/2`, `has_element/2`, selectors, etc
- **Never** tests again raw HTML, **always** use `element/2`, `has_element/2`, and similar: `assert has_element?(view, "#my-form")`
- Instead of relying on testing text content, which can change, favor testing for the presence of key elements
- Focus on testing outcomes rather than implementation details
- Be aware that `Phoenix.Component` functions like `<.form>` might produce different HTML than expected. Test against the output HTML structure, not your mental model of what you expect it to be
- When facing test failures with element selectors, add debug statements to print the actual HTML, but use `LazyHTML` selectors to limit the output, ie:

      html = render(view)
      document = LazyHTML.from_fragment(html)
      matches = LazyHTML.filter(document, "your-complex-selector")
      IO.inspect(matches, label: "Matches")

### Form handling

#### Creating a form from params

If you want to create a form based on `handle_event` params:

    def handle_event("submitted", params, socket) do
      {:noreply, assign(socket, form: to_form(params))}
    end

When you pass a map to `to_form/1`, it assumes said map contains the form params, which are expected to have string keys.

You can also specify a name to nest the params:

    def handle_event("submitted", %{"user" => user_params}, socket) do
      {:noreply, assign(socket, form: to_form(user_params, as: :user))}
    end

#### Creating a form from changesets

When using changesets, the underlying data, form params, and errors are retrieved from it. The `:as` option is automatically computed too. E.g. if you have a user schema:

    defmodule MyApp.Users.User do
      use Ecto.Schema
      ...
    end

And then you create a changeset that you pass to `to_form`:

    %MyApp.Users.User{}
    |> Ecto.Changeset.change()
    |> to_form()

Once the form is submitted, the params will be available under `%{"user" => user_params}`.

In the template, the form form assign can be passed to the `<.form>` function component:

    <.form for={@form} id="todo-form" phx-change="validate" phx-submit="save">
      <.input field={@form[:field]} type="text" />
    </.form>

Always give the form an explicit, unique DOM ID, like `id="todo-form"`.

#### Avoiding form errors

**Always** use a form assigned via `to_form/2` in the LiveView, and the `<.input>` component in the template. In the template **always access forms this**:

    <%!-- ALWAYS do this (valid) --%>
    <.form for={@form} id="my-form">
      <.input field={@form[:field]} type="text" />
    </.form>

And **never** do this:

    <%!-- NEVER do this (invalid) --%>
    <.form for={@changeset} id="my-form">
      <.input field={@changeset[:field]} type="text" />
    </.form>

- You are FORBIDDEN from accessing the changeset in the template as it will cause errors
- **Never** use `<.form let={f} ...>` in the template, instead **always use `<.form for={@form} ...>`**, then drive all form references from the form assign as in `@form[:field]`. The UI should **always** be driven by a `to_form/2` assigned in the LiveView module that is derived from a changeset
<!-- phoenix:liveview-end -->
<!-- ash:guidelines-start -->
## Ash Framework 3.x Guidelines

This project uses Ash 3.x. **Always** use Ash 3 patterns and APIs, not Ash 2.x patterns. Read Ash documentation before attempting to use its features - do not assume prior knowledge of the framework or its conventions.

### Code Structure & Organization

- Organize code around domains and resources
- Each resource should be focused and well-named
- Create domain-specific actions rather than generic CRUD operations
- Put business logic inside actions rather than in external modules
- Use resources to model your domain entities

### Code Interfaces (Ash 3)

**Always** define code interfaces on the domain using the `define` macro in the `resources` block:

```elixir
# In lib/backfill/domain.ex
resources do
  resource Backfill.Resources.Tenant do
    define :create_tenant, action: :create
    define :update_tenant, action: :update
    define :get_tenant, action: :read, get_by: [:id]
    define :list_tenants, action: :read
    define :destroy_tenant, action: :destroy
  end
end
```

For more complex interfaces with custom transformations:

```elixir
define :custom_action do
  action :action_name
  args [:arg1, :arg2]

  custom_input :arg1, MyType do
    transform do
      to :target_field
      using &MyModule.transform_function/1
    end
  end
end
```

Prefer using the primary read action for "get" style code interfaces, and use `get_by` when the field you are looking up by is the primary key or has an identity on the resource.

You can also pass additional inputs before the options:

```elixir
resource ResourceName do
  define :create, action: :action_name, args: [:field1]
end

Domain.create!(field1_value, %{field2: field2_value}, actor: current_user)
```

Generally prefer using the map of extra inputs over defining optional arguments.

Then **always** call these domain functions instead of using `Ash.create`, `Ash.read`, etc:

```elixir
# CORRECT (Ash 3)
Backfill.Domain.create_tenant!(%{name: "Alice", slug: "alice"})
Backfill.Domain.update_tenant!(tenant, %{name: "Bob"})
Backfill.Domain.get_tenant!(id)
Backfill.Domain.list_tenants!()
Backfill.Domain.destroy_tenant!(tenant)

# WRONG (Ash 2.x style - do not use)
Tenant
|> Changeset.for_create(:create, attrs)
|> Ash.create!()
```

**Never** use direct Ash calls in web modules - Don't use `Ash.get!/2` and `Ash.load!/2` directly in LiveViews/Controllers:

```elixir
# BAD - in LiveView/Controller
group = MyResource |> Ash.get!(id) |> Ash.load!(rel: [:nested])

# GOOD - use code interface with get_by
Backfill.Domain.get_tenant!(id, load: [connections: [:secrets]])
```

### Code Interface Options

Prefer passing options directly to code interface functions rather than building queries manually:

```elixir
# PREFERRED - Use the query option for filter, sort, limit, etc.
posts = Backfill.Domain.list_documents!(
  query: [
    filter: [status: :posted],
    sort: [document_date: :desc],
    limit: 10
  ],
  load: [lines: :account],
  tenant: tenant_id
)

# AVOID - Verbose manual query building
query = CanonicalDocument |> Ash.Query.filter(...) |> Ash.Query.load(...)
docs = Ash.read!(query, tenant: tenant_id)
```

Supported options: `load:`, `query:` (which accepts `filter:`, `sort:`, `limit:`, `offset:`, etc.), `page:`, `stream?:`, `tenant:`

### Using Scopes in LiveViews

When using `Ash.Scope`, the scope will typically be assigned to `scope` in LiveViews:

```elixir
# In your LiveView
Backfill.Domain.create_document!(%{...}, scope: socket.assigns.scope)
```

Inside action hooks and callbacks, use the provided context parameter as your scope:

```elixir
|> Ash.Changeset.before_transaction(fn changeset, context ->
  ExternalService.call(changeset, scope: context)
  changeset
end)
```

### Authorization Functions

For each action defined in a code interface, Ash automatically generates corresponding authorization check functions:

- `can_action_name?(actor, params \\ %{}, opts \\ [])` - Returns true/false for authorization checks
- `can_action_name(actor, params \\ %{}, opts \\ [])` - Returns `{:ok, true/false}` or `{:error, reason}`

Example usage:

```elixir
# Check if user can create a document
if Backfill.Domain.can_create_document?(current_user) do
  # Show create button
end

# Check if user can update a specific document
if Backfill.Domain.can_update_document?(current_user, doc) do
  # Show edit button
end
```

### Actions

- Create specific, well-named actions rather than generic ones
- Put all business logic inside action definitions
- Use hooks like `Ash.Changeset.after_action/2`, `Ash.Changeset.before_action/2` to add additional logic inside the same transaction
- Use hooks like `Ash.Changeset.after_transaction/2`, `Ash.Changeset.before_transaction/2` to add additional logic outside the transaction
- Use action arguments for inputs that need validation
- Use preparations to modify queries before execution
- Use changes to modify changesets before execution
- Use validations to validate changesets before execution
- Prefer domain code interfaces to call actions instead of directly building queries/changesets
- A resource could be only generic actions - useful when modeling behavior only

### Querying Data

Use `Ash.Query` to build queries for reading data. **Important: You must `require Ash.Query` if you want to use `Ash.Query.filter/2`, as it is a macro.**

If you see errors like:

```
Ash.Query.filter(MyResource, id == ^id)
error: misplaced operator ^id
```

You are very likely missing `require Ash.Query`.

Common query operations:

```elixir
# Filter
Ash.Query.filter(query, field == value)

# Sort
Ash.Query.sort(query, field: :asc)

# Load relationships
Ash.Query.load(query, [:author, :comments])

# Limit
Ash.Query.limit(query, 10)
```

### Error Handling

Functions to call actions return ok/error tuples. All have `!` variations. **Always use the `!` variations when you want to "let it crash"**, like if looking something up that should definitely exist. Always prefer the raising `!` variation over `{:ok, tenant} = Backfill.Domain.create_tenant(...)`.

All Ash code returns errors in the form of `{:error, error_class}`. Ash categorizes errors into four main classes:

- **Forbidden** (`Ash.Error.Forbidden`) - When a user attempts an action they don't have permission to perform
- **Invalid** (`Ash.Error.Invalid`) - When input data doesn't meet validation requirements
- **Framework** (`Ash.Error.Framework`) - When there's an issue with how Ash is being used
- **Unknown** (`Ash.Error.Unknown`) - For unexpected errors

### Destroy Actions

In Ash 3, the option is `return_destroyed?` not `return_records?`:

```elixir
# CORRECT (Ash 3)
Backfill.Domain.destroy_tenant!(tenant, return_destroyed?: true)

# WRONG (Ash 2.x style)
Backfill.Domain.destroy_tenant!(tenant, return_records?: true)  # This will error
```

### Context Modules

Context modules should use domain functions internally, not direct `Ash.*` calls:

```elixir
# In lib/backfill/tenants.ex
defmodule Backfill.Tenants do
  alias Backfill.Domain

  def create_tenant(attrs) do
    Domain.create_tenant(attrs)
    |> log_activity("created")
  end

  def get_tenant!(id), do: Domain.get_tenant!(id)

  def list_tenants(opts \\ []) do
    search = Keyword.get(opts, :search)

    query =
      Tenant
      |> Query.for_read(:read)
      |> Query.sort(name: :asc)
      |> maybe_search(search)

    Domain.list_tenants!(query: query)
  end
end
```

### Form Changesets

When you need to return changesets for forms (not execute actions), you can still use `Ash.Changeset.for_create/3` and `Ash.Changeset.for_update/3`:

```elixir
def change_tenant(%Tenant{id: nil}, attrs) do
  Changeset.for_create(Tenant, :create, attrs)
end

def change_tenant(%Tenant{} = tenant, attrs) do
  Changeset.for_update(tenant, :update, attrs)
end
```

### Relationships

- Be descriptive with relationship names (e.g., use `:authored_posts` instead of just `:posts`)
- Configure foreign key constraints in your data layer
- Always choose the appropriate relationship type based on your domain model

Relationship types:

```elixir
relationships do
  # belongs_to - adds foreign key to source resource
  belongs_to :tenant, Backfill.Resources.Tenant do
    allow_nil? false
    attribute_type :uuid
  end

  # has_one - foreign key on destination resource
  has_one :profile, Backfill.Resources.Profile

  # has_many - foreign key on destination resource, returns list
  has_many :documents, Backfill.Resources.CanonicalInvoice do
    filter expr(status == :posted)
    sort document_date: :desc
  end

  # many_to_many - requires join resource
  many_to_many :tags, Backfill.Resources.Tag do
    through Backfill.Resources.DocumentTag
    source_attribute_on_join_resource :document_id
    destination_attribute_on_join_resource :tag_id
  end
end
```

Loading relationships:

```elixir
# Using code interface options (preferred)
doc = Backfill.Domain.get_document!(id, load: [:tenant, lines: [:account]], tenant: tenant_id)

# Complex loading with filters
docs = Backfill.Domain.list_documents!(
  query: [
    load: [lines: [filter: [amount: [greater_than: 0]], limit: 5]]
  ],
  tenant: tenant_id
)
```

Prefer to use the `strict?` option when loading to only load necessary fields on related data.

### Migrations and Schema Changes

After creating or modifying Ash code, **always run `mix ash.codegen <short_name_describing_changes>`** to ensure any required additional changes are made (like migrations). The name should be `lower_snake_case`. In a longer dev session use `mix ash.codegen --dev` as you go and at the end run the final codegen with a sensible name describing all changes.

### Authorization

- Use `authorize?: false` only in trusted internal operations. Web and API actions pass their authenticated actor, including admin actions.
- To run actions as a particular user, look that user up and pass it as the `actor` option
- **Always set the actor on the query/changeset/input, not when calling the action**

```elixir
# GOOD
CanonicalDocument
|> Ash.Query.for_read(:read, %{}, actor: current_user)
|> Ash.read!(tenant: tenant_id)

# BAD - DO NOT DO THIS
CanonicalDocument
|> Ash.Query.for_read(:read, %{})
|> Ash.read!(actor: current_user, tenant: tenant_id)
```

### Test Files

Use domain functions for Ash fixtures and pass their tenant explicitly. Wrap
raw Ecto setup and assertions in `Repo.with_tenant(tenant.id, fn -> ... end)`.
That scope ends when the callback returns, including when the SQL sandbox is active.

```elixir
# CORRECT
setup do
  tenant = Backfill.TenantsFixtures.tenant_fixture()

  customer = Backfill.Domains.Finance.create_canonical_customer!(
    %{
      tenant_id: tenant.id,
      canonical: %{
        "source_system" => "test",
        "source_id" => Ecto.UUID.generate(),
        "name" => "Example Customer",
        "currency" => "USD"
      }
    },
    tenant: tenant.id,
    authorize?: false
  )

  {:ok, tenant: tenant, customer: customer}
end

# WRONG
setup do
  tenant = Tenant |> Changeset.for_create(:create, %{...}) |> Ash.create!()
  # Don't do this
end
```

### Identity Constraints in Tests

When testing with concurrent tests, **always** use globally unique values for identity attributes to avoid deadlocks:

```elixir
# CORRECT - Prevents deadlocks
%{
  email: "user-#{System.unique_integer([:positive])}@example.com",
  slug: "tenant-#{System.unique_integer([:positive])}",
  source_id: "inv-#{System.unique_integer([:positive])}"
}

# WRONG - Can cause deadlocks in concurrent tests
%{email: "test@example.com", slug: "test-tenant"}
```

This applies to ANY field used in identity constraints, not just primary keys. Using globally unique values prevents intermittent test failures in CI environments.
<!-- ash:guidelines-end -->
<!-- usage-rules-end -->
