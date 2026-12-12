# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Components.SearchableSelect do
  @moduledoc """
  A stateful searchable dropdown select LiveComponent.

  This component manages its own state (search value, filtered options, open/closed)
  internally, so parent LiveViews don't need boilerplate filter/select handlers.

  ## Usage

      <.live_component
        module={SearchableSelect}
        id="customer-select"
        name="invoice[customer_id]"
        value={@form_data["customer_id"]}
        party_source={{:customer, @tenant.id, @actor}}
        placeholder="Search customers..."
        on_select="customer_selected"
      />

  ## Options format

  For customer and vendor directories, pass `party_source` as
  `{:customer | :vendor, tenant_id, actor}`. Use `:bill_vendor` for bill forms
  that may contain a legacy vendor source reference. The picker resolves the
  selected label separately and only loads suggestions on open or search.

  For local choices, pass `options` as a list of maps with :id and :name keys
  (and optional :secondary):

      [%{id: "123", name: "Acme Corp", secondary: "acme@example.com"}]

  ## Events

  When an option is selected, sends to the parent:

      handle_info({"customer_selected", %{id: "123", name: "Acme Corp"}}, socket)

  The parent handles this single event to update its form state.

  ## Add New Action

      <.live_component
        ...
        add_new_label="Add new customer"
        add_new_event="show_customer_modal"
      />

  Sends `{"show_customer_modal", %{}}` to the parent when clicked.
  """
  use Phoenix.LiveComponent

  alias Backfill.Finance.DirectoryList

  @impl true
  def mount(socket) do
    {:ok,
     socket
     |> assign(:search, "")
     |> assign(:is_open, false)
     |> assign(:filtered_options, [])
     |> assign(:filtered_groups, [])
     |> assign(:highlighted_index, -1)}
  end

  @impl true
  def update(assigns, socket) do
    previous = socket.assigns
    socket = assign(socket, assigns)

    changed? =
      previous[:value] != socket.assigns[:value] or
        previous[:party_source] != socket.assigns[:party_source]

    # A parent (including chat) can replace the selection while this dropdown is searching.
    socket =
      if socket.assigns[:party_source] do
        update_party(socket, changed?)
      else
        update_options(socket, previous, changed?)
      end

    {:ok, socket}
  end

  # Keep an in-progress search and its highlight across unrelated parent updates.
  defp update_party(socket, false), do: socket

  defp update_party(socket, true) do
    {type, tenant_id, actor} = socket.assigns.party_source
    selected = DirectoryList.selected_party(type, tenant_id, actor, socket.assigns.value)

    socket
    |> assign(selected_party: selected, options: [], groups: [], grouped: false)
    |> close()
  end

  defp update_options(socket, previous, selection_changed?) do
    options = socket.assigns[:options] || []
    groups = socket.assigns[:groups] || []
    grouped = socket.assigns[:grouped] || false
    socket = assign(socket, options: options, groups: groups, grouped: grouped)

    cond do
      selection_changed? ->
        close(socket)

      options != previous[:options] or groups != previous[:groups] or
          grouped != previous[:grouped] ->
        socket
        |> filter_results(socket.assigns.search)
        |> assign(:highlighted_index, -1)

      true ->
        socket
    end
  end

  @impl true
  def render(assigns) do
    # A saved vendor source reference can resolve to a different canonical option ID.
    {display_value, selected_id} =
      cond do
        assigns[:party_source] ->
          {option_name(assigns.selected_party), option_id(assigns.selected_party)}

        assigns[:grouped] ->
          {get_display_value_grouped(assigns.value, assigns.groups), assigns.value}

        true ->
          {get_display_value(assigns.value, assigns.options), assigns.value}
      end

    # For grouped mode, flatten options for counting
    flat_options =
      if assigns[:grouped] do
        flatten_groups(assigns.filtered_groups)
      else
        assigns.filtered_options
      end

    assigns =
      assigns
      |> assign(:display_value, display_value)
      |> assign(:selected_id, selected_id)
      |> assign(:show_search, assigns.is_open or assigns.search != "" or is_nil(assigns.value))
      |> assign(:flat_options, flat_options)

    ~H"""
    <div
      id={@id}
      phx-click-away="close"
      phx-target={@myself}
      class={["relative", assigns[:class]]}
    >
      <%!-- Hidden input for form submission --%>
      <input type="hidden" name={@name} value={@value || ""} />

      <%!-- Search input --%>
      <div class="relative">
        <input
          type="text"
          id={"#{@id}-input"}
          name={"#{@id}-search"}
          value={if @show_search, do: @search, else: @display_value}
          placeholder={assigns[:placeholder] || "Search..."}
          disabled={assigns[:disabled]}
          autocomplete="off"
          role="combobox"
          aria-autocomplete="list"
          aria-controls={"#{@id}-dropdown"}
          aria-expanded={to_string(@is_open)}
          aria-activedescendant={
            if @is_open and @highlighted_index >= 0,
              do: "#{@id}-dropdown-option-#{@highlighted_index}"
          }
          data-selected-label={@display_value}
          phx-hook="SearchableSelect"
          phx-focus="open"
          phx-target={@myself}
          class={[
            "input input-bordered w-full rounded-lg focus:border-primary focus:ring-2 focus:ring-primary focus:outline-none",
            (assigns[:allow_clear] != false and @value != nil and @value != "") && "pr-14",
            (assigns[:allow_clear] == false or @value == nil or @value == "") && "pr-8",
            assigns[:disabled] && "input-disabled",
            assigns[:input_class]
          ]}
        />
        <div class="absolute inset-y-0 right-0 flex items-center gap-1 pr-2">
          <%!-- Clear button --%>
          <%= if assigns[:allow_clear] != false and @value != nil and @value != "" and !assigns[:disabled] do %>
            <button
              type="button"
              phx-click="clear"
              phx-target={@myself}
              class="p-0.5 text-base-content/40 hover:text-base-content/70 transition-colors"
              title="Clear selection"
            >
              <svg class="size-4" fill="none" stroke="currentColor" viewBox="0 0 24 24">
                <path stroke-linecap="round" stroke-linejoin="round" stroke-width="2" d="M6 18L18 6M6 6l12 12" />
              </svg>
            </button>
          <% end %>
          <%!-- Dropdown arrow --%>
          <div class="pointer-events-none">
            <svg class={["size-4 text-base-content/50", @is_open && "rotate-180"]} fill="none" stroke="currentColor" viewBox="0 0 24 24">
              <path stroke-linecap="round" stroke-linejoin="round" stroke-width="2" d="M19 9l-7 7-7-7" />
            </svg>
          </div>
        </div>
      </div>

      <%!-- Dropdown — when float? is true, teleport to <body> via phx-portal
           so position:fixed can't be trapped by an ancestor's stacking context
           (e.g. a sticky frozen grid cell with z-index). LiveView's click-away
           remains aware of the portal source, so clicks on options don't fire
           phx-click-away on our root. --%>
      <%= if @is_open and assigns[:float?] == true do %>
        <.portal id={"#{@id}-dropdown-portal"} target="body">
          <.dropdown_body
            id={"#{@id}-dropdown"}
            anchor_id={"#{@id}-input"}
            hook="FloatingDropdown"
            float?={true}
            add_new_label={assigns[:add_new_label]}
            add_new_event={assigns[:add_new_event]}
            grouped={assigns[:grouped]}
            flat_options={@flat_options}
            filtered_options={@filtered_options}
            filtered_groups={@filtered_groups}
            highlighted_index={@highlighted_index}
            value={@selected_id}
            myself={@myself}
          />
        </.portal>
      <% end %>
      <%= if @is_open and assigns[:float?] != true do %>
        <.dropdown_body
          id={"#{@id}-dropdown"}
          anchor_id={"#{@id}-input"}
          hook="ScrollToSelected"
          float?={false}
          add_new_label={assigns[:add_new_label]}
          add_new_event={assigns[:add_new_event]}
          grouped={assigns[:grouped]}
          flat_options={@flat_options}
          filtered_options={@filtered_options}
          filtered_groups={@filtered_groups}
          highlighted_index={@highlighted_index}
          value={@selected_id}
          myself={@myself}
        />
      <% end %>
    </div>
    """
  end

  attr(:id, :string, required: true)
  attr(:anchor_id, :string, required: true)
  attr(:hook, :string, required: true)
  attr(:float?, :boolean, required: true)
  attr(:add_new_label, :any, default: nil)
  attr(:add_new_event, :any, default: nil)
  attr(:grouped, :boolean, default: false)
  attr(:flat_options, :list, required: true)
  attr(:filtered_options, :list, required: true)
  attr(:filtered_groups, :list, default: [])
  attr(:highlighted_index, :integer, required: true)
  attr(:value, :any, required: true)
  attr(:myself, :any, required: true)

  defp dropdown_body(assigns) do
    ~H"""
    <div
      id={@id}
      phx-hook={@hook}
      data-anchor-id={@anchor_id}
      role="listbox"
      class={[
        "min-w-64 bg-base-100 border border-neutral rounded-lg shadow-lg max-h-60 overflow-auto",
        if(@float?, do: "fixed z-[9999] m-0", else: "absolute z-[100] w-full mt-1"),
        (@grouped or (@add_new_label && @add_new_event)) && "scroll-pt-8"
      ]}
    >
      <%= if @add_new_label && @add_new_event do %>
        <div
          phx-click="add_new"
          phx-target={@myself}
          class="sticky top-0 z-10 px-3 py-2 text-sm font-medium text-primary bg-base-100 border-b border-neutral cursor-pointer hover:bg-primary/5 flex items-center gap-2"
        >
          <svg class="size-4" fill="none" stroke="currentColor" viewBox="0 0 24 24">
            <path stroke-linecap="round" stroke-linejoin="round" stroke-width="2" d="M12 4v16m8-8H4" />
          </svg>
          {@add_new_label}
        </div>
      <% end %>

      <%= if @grouped do %>
        <%= if length(@flat_options) == 0 do %>
          <div class="px-3 py-2 text-sm text-base-content/50 italic">
            No results found
          </div>
        <% else %>
          <% flat_with_index = build_flat_index(@filtered_groups) %>
          <%= for {label, group_options} <- @filtered_groups do %>
            <%= if length(group_options) > 0 do %>
              <.group_header label={label} />
              <%= for option <- group_options do %>
                <% idx = Map.get(flat_with_index, option_id(option), -1) %>
                <.option_item
                  option={option}
                  dom_id={"#{@id}-option-#{idx}"}
                  selected={option_id(option) == @value}
                  highlighted={idx == @highlighted_index}
                  myself={@myself}
                />
              <% end %>
            <% end %>
          <% end %>
        <% end %>
      <% else %>
        <%= if length(@filtered_options) == 0 do %>
          <div class="px-3 py-2 text-sm text-base-content/50 italic">
            No results found
          </div>
        <% else %>
          <%= for {option, idx} <- Enum.with_index(@filtered_options) do %>
            <.option_item
              option={option}
              dom_id={"#{@id}-option-#{idx}"}
              selected={option_id(option) == @value}
              highlighted={idx == @highlighted_index}
              myself={@myself}
            />
          <% end %>
        <% end %>
      <% end %>
    </div>
    """
  end

  attr(:label, :string, required: true)

  defp group_header(assigns) do
    ~H"""
    <div class="sticky top-0 px-3 py-1.5 text-xs font-semibold text-base-content/60 bg-base-200 uppercase tracking-wide">
      {@label}
    </div>
    """
  end

  attr(:option, :any, required: true)
  attr(:dom_id, :string, required: true)
  attr(:selected, :boolean, default: false)
  attr(:highlighted, :boolean, default: false)
  attr(:myself, :any, required: true)

  defp option_item(assigns) do
    {id, name} = option_tuple(assigns.option)
    secondary = option_secondary(assigns.option)
    depth = option_depth(assigns.option)
    assigns = assign(assigns, id: id, name: name, secondary: secondary, depth: depth)

    ~H"""
    <div
      id={@dom_id}
      phx-click="select"
      phx-value-id={@id}
      phx-value-name={@name}
      phx-target={@myself}
      data-selected={to_string(@selected)}
      role="option"
      aria-selected={to_string(@selected)}
      class={[
        "py-2 cursor-pointer transition-colors",
        @highlighted && "bg-primary/10 text-base-content outline-2 -outline-offset-2 outline-primary",
        @selected && not @highlighted && "bg-primary/10 text-primary",
        not @selected && not @highlighted && "hover:bg-base-200"
      ]}
      style={if @depth && @depth > 0, do: "padding-left: #{0.75 + @depth * 1}rem; padding-right: 0.75rem;", else: "padding-left: 0.75rem; padding-right: 0.75rem;"}
    >
      <div class="flex items-center gap-2">
        <%= if @depth && @depth > 0 do %>
          <span class="text-base-content/30 text-xs">└</span>
        <% end %>
        <div class="flex-1 min-w-0">
          <div class={["text-sm font-medium truncate", @depth && @depth > 0 && "text-base-content/80"]}>
            {@name}
          </div>
          <%= if @secondary && (is_nil(@depth) || @depth == 0) do %>
            <div class="text-xs text-base-content/60 truncate">{@secondary}</div>
          <% end %>
        </div>
      </div>
    </div>
    """
  end

  # ============================================================================
  # Event Handlers
  # ============================================================================

  @impl true
  def handle_event("open", _params, socket), do: {:noreply, open_results(socket, "")}

  @impl true
  def handle_event("close", _params, socket), do: {:noreply, close(socket)}

  @impl true
  def handle_event("search", params, socket) do
    # Older form-bound clients send the input name as the key.
    search = String.trim(params["value"] || params["#{socket.assigns.id}-search"] || "")
    {:noreply, open_results(socket, search)}
  end

  @impl true
  def handle_event("keydown", %{"key" => key}, socket) when key in ["ArrowDown", "ArrowUp"] do
    # Escape and Enter leave the input focused, so reopening need not fire phx-focus.
    socket = if socket.assigns.is_open, do: socket, else: open_results(socket, "")
    current = socket.assigns.highlighted_index
    last = length(get_flat_options(socket)) - 1

    index =
      case key do
        "ArrowDown" -> min(current + 1, last)
        "ArrowUp" when current < 0 -> last
        "ArrowUp" -> max(current - 1, 0)
      end

    {:noreply, assign(socket, is_open: true, highlighted_index: index)}
  end

  @impl true
  def handle_event("keydown", %{"key" => "Enter"}, socket) do
    idx = socket.assigns.highlighted_index
    flat_options = get_flat_options(socket)

    if socket.assigns.is_open and idx >= 0 and idx < length(flat_options) do
      option = Enum.at(flat_options, idx)
      {id, name} = option_tuple(option)
      send_select(socket, id, name)
    else
      {:noreply, socket}
    end
  end

  @impl true
  def handle_event("keydown", %{"key" => "Escape"}, socket) do
    handle_event("close", %{}, socket)
  end

  @impl true
  def handle_event("keydown", _params, socket) do
    {:noreply, socket}
  end

  @impl true
  def handle_event("select", %{"id" => id}, socket) do
    # A click on the old list can arrive after a parent refresh.
    case Enum.find(get_flat_options(socket), &(to_string(option_id(&1)) == id)) do
      nil -> {:noreply, socket}
      option -> send_select(socket, id, option_name(option))
    end
  end

  @impl true
  def handle_event("clear", _params, socket) do
    send_select(socket, "", "")
  end

  @impl true
  def handle_event("add_new", _params, socket) do
    if event = socket.assigns[:add_new_event] do
      payload =
        (socket.assigns[:add_new_payload] || %{})
        |> maybe_put_transaction_id(socket.assigns[:transaction_id])
        |> Map.put(:search, socket.assigns.search)

      send(self(), {event, payload})
    end

    {:noreply, close(socket)}
  end

  defp maybe_put_transaction_id(payload, nil), do: payload

  defp maybe_put_transaction_id(payload, transaction_id),
    do: Map.put(payload, :transaction_id, transaction_id)

  # ============================================================================
  # Helpers
  # ============================================================================

  defp open_results(socket, search) do
    socket = filter_results(socket, search)
    index = if match?([_], get_flat_options(socket)), do: 0, else: -1
    assign(socket, is_open: true, search: search, highlighted_index: index)
  end

  defp filter_results(%{assigns: %{party_source: {type, tenant_id, actor}}} = socket, search) do
    options = DirectoryList.search_parties(type, tenant_id, actor, search)
    assign(socket, :filtered_options, options)
  end

  defp filter_results(socket, search) do
    socket
    |> assign(:filtered_options, filter_options(socket.assigns.options, search))
    |> assign(:filtered_groups, filter_groups(socket.assigns.groups, search))
  end

  defp close(socket) do
    assign(socket,
      is_open: false,
      search: "",
      filtered_options: socket.assigns.options,
      filtered_groups: socket.assigns.groups,
      highlighted_index: -1
    )
  end

  defp send_select(socket, id, name) do
    if event = socket.assigns[:on_select] do
      # Include transaction_id if provided (for line item contexts)
      payload =
        if tid = socket.assigns[:transaction_id] do
          %{id: id, name: name, transaction_id: tid}
        else
          %{id: id, name: name}
        end

      case socket.assigns[:notify_component] do
        {module, id} -> Phoenix.LiveView.send_update(module, id: id, selection: {event, payload})
        nil -> send(self(), {event, payload})
      end
    end

    {:noreply, close(socket)}
  end

  defp filter_options(options, "") do
    options
  end

  defp filter_options(options, search) do
    search_lower = String.downcase(search)

    # First pass: find all options that directly match the search
    matching_ids =
      options
      |> Enum.filter(fn option ->
        {_id, name} = option_tuple(option)
        secondary = option_secondary(option) || ""

        String.contains?(String.downcase(name), search_lower) or
          String.contains?(String.downcase(secondary), search_lower)
      end)
      |> MapSet.new(&option_id/1)

    # Second pass: for hierarchical options, include parent accounts of matching children
    # Build a set of parent paths that need to be included
    parent_paths_to_include =
      options
      |> Enum.filter(fn option ->
        id = option_id(option)
        depth = option_depth(option)
        MapSet.member?(matching_ids, id) and depth != nil and depth > 0
      end)
      |> Enum.flat_map(fn option ->
        # Get the parent path from secondary (e.g., "Office expenses" or "Office expenses:Subcategory")
        secondary = option_secondary(option) || ""
        # Split and build all ancestor paths
        build_ancestor_paths(secondary)
      end)
      |> MapSet.new()

    # Third pass: filter to include matches + their ancestors at any depth
    Enum.filter(options, fn option ->
      id = option_id(option)
      {_id, name} = option_tuple(option)
      secondary = option_secondary(option) || ""
      depth = option_depth(option)

      # Include if directly matches
      directly_matches = MapSet.member?(matching_ids, id)

      # Include if this is an ancestor account that has matching descendants
      # For depth 0: check if account name matches a parent path
      # For depth > 0: check if the full path (secondary:name) matches a parent path
      is_needed_ancestor =
        if depth == nil do
          false
        else
          account_name = extract_account_name(name)

          full_path =
            if secondary == "" do
              account_name
            else
              "#{secondary}:#{account_name}"
            end

          MapSet.member?(parent_paths_to_include, account_name) or
            MapSet.member?(parent_paths_to_include, full_path)
        end

      directly_matches or is_needed_ancestor
    end)
  end

  # Build all ancestor paths from a hierarchical path
  # "Office expenses:Software" -> ["Office expenses", "Office expenses:Software"]
  defp build_ancestor_paths(""), do: []

  defp build_ancestor_paths(path) do
    parts = String.split(path, ":")

    parts
    |> Enum.with_index(1)
    |> Enum.map(fn {_part, idx} ->
      parts |> Enum.take(idx) |> Enum.join(":")
    end)
  end

  # Extract account name from display string like "6100 Office expenses" -> "Office expenses"
  defp extract_account_name(name) do
    case Regex.run(~r/^\d+\s+(.+)$/, name) do
      [_, account_name] -> account_name
      _ -> name
    end
  end

  defp filter_groups(groups, "") do
    groups
  end

  defp filter_groups(groups, search) do
    search_lower = String.downcase(search)

    groups
    |> Enum.map(fn {label, options} ->
      filtered =
        Enum.filter(options, fn option ->
          {_id, name} = option_tuple(option)
          secondary = option_secondary(option) || ""

          String.contains?(String.downcase(name), search_lower) or
            String.contains?(String.downcase(secondary), search_lower)
        end)

      {label, filtered}
    end)
    |> Enum.filter(fn {_label, options} -> options != [] end)
  end

  defp flatten_groups(groups) do
    Enum.flat_map(groups, fn {_label, options} -> options end)
  end

  defp build_flat_index(groups) do
    groups
    |> Enum.flat_map(fn {_label, options} -> options end)
    |> Enum.with_index()
    |> Enum.map(fn {option, idx} -> {option_id(option), idx} end)
    |> Map.new()
  end

  defp get_flat_options(socket) do
    if socket.assigns[:grouped] do
      flatten_groups(socket.assigns.filtered_groups)
    else
      socket.assigns.filtered_options
    end
  end

  defp get_display_value(nil, _options), do: ""
  defp get_display_value("", _options), do: ""

  defp get_display_value(value, options) do
    case Enum.find(options, fn opt -> option_id(opt) == value end) do
      nil -> ""
      option -> option_full_name(option) || option_name(option)
    end
  end

  defp get_display_value_grouped(nil, _groups), do: ""
  defp get_display_value_grouped("", _groups), do: ""

  defp get_display_value_grouped(value, groups) do
    groups
    |> Enum.flat_map(fn {_label, options} -> options end)
    |> Enum.find(fn opt -> option_id(opt) == value end)
    |> case do
      nil -> ""
      option -> option_full_name(option) || option_name(option)
    end
  end

  defp option_id(%{id: id}), do: id
  defp option_id({id, _name}), do: id
  defp option_id({id, _name, _secondary}), do: id
  defp option_id(_), do: nil

  defp option_name(%{name: name}), do: name
  defp option_name({_id, name}), do: name
  defp option_name({_id, name, _secondary}), do: name
  defp option_name(_), do: ""

  defp option_secondary(%{secondary: secondary}), do: secondary
  defp option_secondary({_id, _name, secondary}), do: secondary
  defp option_secondary(_), do: nil

  defp option_full_name(%{full_name: full_name}), do: full_name
  defp option_full_name(_), do: nil

  defp option_depth(%{depth: depth}), do: depth
  defp option_depth(_), do: nil

  defp option_tuple(%{id: id, name: name}), do: {id, name}
  defp option_tuple({id, name}), do: {id, name}
  defp option_tuple({id, name, _secondary}), do: {id, name}
  defp option_tuple(_), do: {nil, ""}
end
