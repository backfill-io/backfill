# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.Components.ActivityTab do
  @moduledoc """
  LiveComponent for rendering a merged timeline of audit events and canonical
  versions in the record-level Activity tab.

  Version entries preserve the old Versions tab affordances while living in the
  same chronological feed as audit events. Presenters can supply summary lines,
  version and amount labels and extra comparison fields without changing the version.
  """
  use Phoenix.LiveComponent

  import BackfillWeb.CoreComponents, only: [icon: 1]

  alias Backfill.Domains.Document
  alias BackfillWeb.Helpers.DocumentReference
  alias BackfillWeb.Helpers.Formatting

  @impl true
  def mount(socket) do
    {:ok,
     socket
     |> assign(:expanded_version_id, nil)
     |> assign(:expanded_diff, nil)}
  end

  @impl true
  def update(assigns, socket) do
    timeline = Map.get(assigns, :timeline, [])

    socket =
      socket
      |> assign(:id, assigns.id)
      |> assign(:timeline, timeline)
      |> assign(:tenant, Map.get(assigns, :tenant))
      |> assign(:actor, Map.get(assigns, :actor))
      |> collapse_missing_version(timeline)

    {:ok, socket}
  end

  @impl true
  def handle_event("toggle_version_detail", %{"version-id" => version_id}, socket) do
    socket =
      if socket.assigns.expanded_version_id == version_id do
        socket
        |> assign(:expanded_version_id, nil)
        |> assign(:expanded_diff, nil)
      else
        expand_version(socket, version_id)
      end

    {:noreply, socket}
  end

  defp collapse_missing_version(socket, timeline) do
    expanded_version_id = socket.assigns[:expanded_version_id]

    cond do
      is_nil(expanded_version_id) ->
        socket

      Enum.any?(timeline, &version_item_id?(&1, expanded_version_id)) ->
        socket

      true ->
        socket
        |> assign(:expanded_version_id, nil)
        |> assign(:expanded_diff, nil)
    end
  end

  defp version_item_id?(%{type: :version, data: version}, version_id),
    do: version.id == version_id

  defp version_item_id?(_item, _version_id), do: false

  defp expand_version(socket, version_id) do
    version =
      socket.assigns.timeline
      |> Enum.find_value(fn
        %{type: :version, data: %{id: ^version_id} = version} -> version
        _item -> nil
      end)

    cond do
      is_nil(version) ->
        socket

      is_nil(Map.get(version, :parent_version_id)) ->
        socket
        |> assign(:expanded_version_id, version_id)
        |> assign(:expanded_diff, %{
          fields: [],
          lines: %{added: [], removed: [], modified: []},
          initial: true
        })

      true ->
        compare_version(socket, version)
    end
  end

  defp compare_version(socket, version) do
    tenant_id = tenant_id(socket.assigns.tenant)
    actor = socket.assigns[:actor]
    opts = if actor, do: [tenant: tenant_id, actor: actor], else: [tenant: tenant_id]

    case Document.compare_versions(version.parent_version_id, version.id, opts) do
      {:ok, comparison} ->
        socket
        |> assign(:expanded_version_id, version.id)
        |> assign(:expanded_diff, comparison.detail)

      {:error, _reason} ->
        socket
        |> assign(:expanded_version_id, version.id)
        |> assign(:expanded_diff, %{unavailable: true})
    end
  end

  defp tenant_id(%{id: id}), do: id
  defp tenant_id(id), do: id

  # ============================================================================
  # Render
  # ============================================================================

  @impl true
  def render(assigns) do
    assigns = assign(assigns, :last_timeline_index, length(assigns.timeline) - 1)

    ~H"""
    <div id={@id} class="space-y-1">
      <%= if @timeline == [] do %>
        <div class="flex items-center justify-center h-32 text-base-content/50 text-sm">
          No activity recorded yet.
        </div>
      <% else %>
        <div>
          <%= for {item, index} <- Enum.with_index(@timeline) do %>
            <.timeline_item
              item={item}
              first={index == 0}
              last={index == @last_timeline_index}
              expanded_version_id={@expanded_version_id}
              expanded_diff={@expanded_diff}
              myself={@myself}
            />
          <% end %>
        </div>
      <% end %>
    </div>
    """
  end

  attr(:icon_name, :string, required: true)
  attr(:icon_class, :string, required: true)
  attr(:marker_class, :string, required: true)
  attr(:first, :boolean, default: false)
  attr(:last, :boolean, default: false)

  defp timeline_marker(assigns) do
    ~H"""
    <div class="relative flex w-8 shrink-0 justify-center self-stretch" aria-hidden="true">
      <div :if={not @first} class="absolute top-0 h-1 w-px bg-base-300" />
      <div :if={not @last} class="absolute top-6 bottom-0 w-px bg-base-300" />
      <div class={[
        "relative z-10 mt-1 size-5 rounded-full flex items-center justify-center ring-4 ring-base-100",
        @marker_class
      ]}>
        <.icon name={@icon_name} class={"size-3 #{@icon_class}"} />
      </div>
    </div>
    """
  end

  attr(:item, :map, required: true)
  attr(:expanded_version_id, :string, default: nil)
  attr(:expanded_diff, :map, default: nil)
  attr(:myself, :any, required: true)
  attr(:first, :boolean, default: false)
  attr(:last, :boolean, default: false)

  defp timeline_item(%{item: %{type: :audit}} = assigns) do
    event = assigns.item.data
    event_id = Map.get(event, :id) || Map.get(event, "id") || :erlang.phash2(event)
    metadata = Map.get(event, :metadata) || Map.get(event, "metadata") || %{}
    actor_label = Map.get(event, :actor_label) || Map.get(event, :actor_type) || "System"

    assigns =
      assigns
      |> assign(:event, event)
      |> assign(:event_id, event_id)
      |> assign(:metadata, metadata)
      |> assign(:actor_label, actor_label)
      |> assign(:timestamp, assigns.item.timestamp)
      |> assign(:summary, audit_summary(event, assigns.item.summary))

    ~H"""
    <div id={"activity-event-#{@event_id}"} class="relative flex gap-3 pb-4">
      <.timeline_marker
        icon_name="hero-user"
        icon_class="text-primary"
        marker_class="bg-primary/20"
        first={@first}
        last={@last}
      />

      <div class="flex-1 min-w-0 pt-0.5">
        <div class="flex items-baseline gap-2">
          <span class="text-sm font-medium text-base-content">
            {@actor_label}
          </span>
          <span class="text-xs text-base-content/40" title={format_full_timestamp(@timestamp)}>
            {format_relative_time(@timestamp)}
          </span>
        </div>
        <p class="text-sm text-base-content/70 mt-0.5">{@summary}</p>

        <%!-- Metadata expansion --%>
        <%= if @metadata != %{} && Map.get(@metadata, "changes") do %>
          <details class="mt-2">
            <summary class="text-xs text-primary cursor-pointer hover:underline">
              View changes
            </summary>
            <div class="mt-1 text-xs bg-base-200 rounded p-2 overflow-x-auto">
              <table class="w-full">
                <tbody>
                  <%= for {field, value} <- Map.get(@metadata, "changes", %{}) do %>
                    <tr class="border-b border-base-300 last:border-0">
                      <td class="py-1 pr-3 text-base-content/50 whitespace-nowrap align-top">
                        {humanize_field(field)}
                      </td>
                      <td class="py-1 text-base-content">
                        {format_change_value(value)}
                      </td>
                    </tr>
                  <% end %>
                </tbody>
              </table>
            </div>
          </details>
        <% end %>
      </div>
    </div>
    """
  end

  defp timeline_item(%{item: %{type: :version}} = assigns) do
    version = assigns.item.data
    change_summary = assigns.item[:summary_lines] || build_change_summary(version)
    is_initial = is_nil(Map.get(version, :parent_version_id))
    expanded = version.id == assigns.expanded_version_id

    assigns =
      assigns
      |> assign(:version, version)
      |> assign(:timestamp, assigns.item.timestamp)
      |> assign(:summary, assigns.item.summary)
      |> assign(:version_number, Map.get(assigns.item, :version_number))
      |> assign(:amount, assigns.item[:amount_label] || format_amount(version))
      |> assign(:change_summary, change_summary)
      |> assign(:is_initial, is_initial)
      |> assign(:expanded, expanded)
      |> assign(:diff, if(expanded, do: assigns.expanded_diff))

    ~H"""
    <div id={"activity-version-#{@version.id}"} class="relative flex gap-3 pb-4" data-version-id={@version.id}>
      <.timeline_marker
        icon_name="hero-document-text"
        icon_class="text-info"
        marker_class="bg-info/20"
        first={@first}
        last={@last}
      />

      <div class="flex-1 min-w-0">
        <div
          class={[
            "rounded-lg py-2 pr-3 pl-0 -mt-1 transition-colors",
            not @is_initial && "cursor-pointer hover:bg-base-200/50"
          ]}
          phx-click={unless(@is_initial, do: "toggle_version_detail")}
          phx-value-version-id={@version.id}
          phx-target={@myself}
        >
          <div class="flex items-center justify-between gap-4">
            <div class="min-w-0">
              <div class="flex items-center gap-2">
                <span class="text-sm font-semibold text-base-content">
                  v{@version_number || "?"}
                </span>
                <span class="text-sm text-base-content/60">
                  · {@item[:version_label] || humanize_version_type(Map.get(@version, :version_type))}
                </span>
                <span
                  :if={Map.get(@version, :latest)}
                  class="px-1.5 py-0.5 text-xs font-medium rounded bg-primary/15 text-primary"
                >
                  {@item[:current_label] || "Current"}
                </span>
              </div>
              <div class="text-xs text-base-content/50 mt-1" title={format_full_timestamp(@timestamp)}>
                {Formatting.format_datetime(@timestamp)}
              </div>
            </div>

            <div class="flex items-center gap-3 shrink-0">
              <span :if={@amount != ""} class="text-sm font-mono text-base-content/70">
                {@amount}
              </span>
              <div :if={not @is_initial} class="flex items-center gap-1 text-base-content/40">
                <span class="text-xs">{if @expanded, do: "Hide", else: "Details"}</span>
                <.icon
                  name="hero-chevron-down"
                  class={chevron_class(@expanded)}
                />
              </div>
            </div>
          </div>

          <div :if={@change_summary != []} class="mt-1.5 text-xs text-base-content/70 space-y-0.5">
            <%= for line <- @change_summary do %>
              <div>{line}</div>
            <% end %>
          </div>

          <p :if={@change_summary == []} class="text-sm text-base-content/70 mt-1.5">
            {@summary}
          </p>
        </div>

        <%= if @expanded && @diff do %>
          <div class="mt-1 rounded-lg border border-neutral/30 overflow-hidden">
            <.expanded_diff_view diff={@diff} extra_fields={@item[:extra_fields] || []} />
          </div>
        <% end %>
      </div>
    </div>
    """
  end

  defp timeline_item(assigns) do
    ~H"""
    <div id={@item[:id] && "activity-event-#{@item.id}"} class="relative flex gap-3 pb-4">
      <.timeline_marker
        icon_name="hero-clock"
        icon_class="text-base-content/50"
        marker_class="bg-base-300"
        first={@first}
        last={@last}
      />
      <div class="flex-1">
        <div class="flex items-baseline justify-between gap-2">
          <p class="text-sm text-base-content/70">{@item.summary || "Event recorded"}</p>
          <span :if={@item[:amount_label]} class="text-sm font-mono">{@item.amount_label}</span>
        </div>
        <span class="text-xs text-base-content/40">
          {@item[:timestamp_label] || format_relative_time(@item.timestamp)}
        </span>
        <div :for={line <- @item[:summary_lines] || []} class="text-sm text-base-content/80">{line}</div>
      </div>
    </div>
    """
  end

  attr(:diff, :map, required: true)
  attr(:extra_fields, :list, required: true)

  defp expanded_diff_view(assigns) do
    {fields, added_lines, removed_lines, modified_lines} = diff_sections(assigns.diff)
    fields = fields ++ assigns.extra_fields

    assigns =
      assigns
      |> assign(:fields, fields)
      |> assign(:added_lines, added_lines)
      |> assign(:removed_lines, removed_lines)
      |> assign(:modified_lines, modified_lines)
      |> assign(
        :has_changes,
        diff_has_changes?(fields, added_lines, removed_lines, modified_lines)
      )
      |> assign(:initial, assigns.diff[:initial] == true)

    ~H"""
    <div class="p-3 bg-base-200/20 space-y-3">
      <%= if @initial do %>
        <div class="text-sm text-base-content/50 italic">
          Initial version has no previous version to compare against.
        </div>
      <% else %>
        <.field_changes_table :if={@fields != []} fields={@fields} />
        <.line_changes_list
          :if={line_changes?(@added_lines, @removed_lines, @modified_lines)}
          added_lines={@added_lines}
          removed_lines={@removed_lines}
          modified_lines={@modified_lines}
        />

        <div :if={@diff[:unavailable] || not @has_changes} class="text-sm text-base-content/50 italic">
          {if @diff[:unavailable],
            do: "Version comparison unavailable.",
            else: "No differences detected between versions."}
        </div>
      <% end %>
    </div>
    """
  end

  attr(:fields, :list, required: true)

  defp field_changes_table(assigns) do
    ~H"""
    <div>
      <h4 class="text-xs font-semibold text-base-content/70 uppercase tracking-wider mb-2">Field Changes</h4>
      <div class="rounded-md border border-neutral/30 overflow-hidden">
        <table class="w-full text-xs">
          <thead>
            <tr class="bg-base-200/50 border-b border-neutral/30">
              <th class="text-left px-3 py-1.5 text-base-content/50 font-medium w-1/4">Field</th>
              <th class="text-left px-3 py-1.5 text-base-content/50 font-medium w-1/3">Old Value</th>
              <th class="text-left px-3 py-1.5 text-base-content/50 font-medium w-[30px]"></th>
              <th class="text-left px-3 py-1.5 text-base-content/50 font-medium w-1/3">New Value</th>
            </tr>
          </thead>
          <tbody class="divide-y divide-neutral/20">
            <%= for field <- @fields do %>
              <.diff_field_row field={field} />
            <% end %>
          </tbody>
        </table>
      </div>
    </div>
    """
  end

  attr(:added_lines, :list, required: true)
  attr(:removed_lines, :list, required: true)
  attr(:modified_lines, :list, required: true)

  defp line_changes_list(assigns) do
    ~H"""
    <div>
      <h4 class="text-xs font-semibold text-base-content/70 uppercase tracking-wider mb-2">Line Item Changes</h4>
      <div class="space-y-2">
        <%= for line <- @added_lines do %>
          <.added_line_change line={line} />
        <% end %>

        <%= for line <- @removed_lines do %>
          <.removed_line_change line={line} />
        <% end %>

        <%= for line <- @modified_lines do %>
          <.modified_line_change line={line} />
        <% end %>
      </div>
    </div>
    """
  end

  attr(:line, :map, required: true)

  defp added_line_change(assigns) do
    ~H"""
    <div class="flex items-center gap-2 px-3 py-2 rounded-md bg-success/10 border border-success/20">
      <span class="text-success text-xs font-bold">+</span>
      <span class="text-xs text-base-content flex-1">{line_description(@line)}</span>
      <span class="text-xs font-mono text-success">{line_amount(@line)}</span>
    </div>
    """
  end

  attr(:line, :map, required: true)

  defp removed_line_change(assigns) do
    ~H"""
    <div class="flex items-center gap-2 px-3 py-2 rounded-md bg-error/10 border border-error/20">
      <span class="text-error text-xs font-bold">-</span>
      <span class="text-xs text-base-content/60 flex-1 line-through">{line_description(@line)}</span>
      <span class="text-xs font-mono text-error line-through">{line_amount(@line)}</span>
    </div>
    """
  end

  attr(:line, :map, required: true)

  defp modified_line_change(assigns) do
    ~H"""
    <div class="px-3 py-2 rounded-md bg-warning/10 border border-warning/20">
      <div class="flex items-center gap-2 mb-1">
        <span class="text-warning text-xs font-bold">~</span>
        <span class="text-xs text-base-content font-medium">
          Line {line_label(@line)}
        </span>
      </div>
      <%= if changes = (@line[:changes] || @line["changes"]) do %>
        <div class="ml-4 space-y-0.5">
          <%= for change <- changes do %>
            <.modified_line_field change={change} />
          <% end %>
        </div>
      <% end %>
    </div>
    """
  end

  attr(:change, :map, required: true)

  defp modified_line_field(assigns) do
    ~H"""
    <div class="text-xs">
      <span class="text-base-content/60">{humanize_field(@change[:field] || @change["field"])}:</span>
      <span class="text-base-content/40 line-through ml-1">{format_display_value(@change[:from] || @change[:old] || @change["from"] || @change["old"])}</span>
      <span class="text-base-content/30 mx-1">&rarr;</span>
      <span class="text-base-content">{format_display_value(@change[:to] || @change[:new] || @change["to"] || @change["new"])}</span>
    </div>
    """
  end

  attr(:field, :map, required: true)

  defp diff_field_row(assigns) do
    type = assigns.field[:type] || assigns.field["type"]
    assigns = assign(assigns, :type, type)

    ~H"""
    <tr class={[
      @type == "added" && "bg-success/5",
      @type == "removed" && "bg-error/5",
      @type == "modified" && "bg-warning/5"
    ]}>
      <td class="px-3 py-1.5 font-medium text-base-content/70">
        {@field[:label] || humanize_field(@field[:field] || @field["field"])}
      </td>
      <td class="px-3 py-1.5 text-base-content/40">
        <%= if @type == "added" do %>
          <span class="italic">-</span>
        <% else %>
          <span class="line-through">{@field[:old_text] || format_display_value(@field[:old] || @field["old"])}</span>
        <% end %>
      </td>
      <td class="px-3 py-1.5 text-base-content/30 text-center">&rarr;</td>
      <td class="px-3 py-1.5 text-base-content">
        <%= if @type == "removed" do %>
          <span class="italic">-</span>
        <% else %>
          {@field[:new_text] || format_display_value(@field[:new] || @field["new"])}
        <% end %>
      </td>
    </tr>
    """
  end

  # ============================================================================
  # Helpers
  # ============================================================================

  defp chevron_class(true), do: "size-4 rotate-180"
  defp chevron_class(false), do: "size-4"

  defp diff_sections(diff) do
    lines = map_value(diff, :lines, %{})

    {
      map_value(diff, :fields, []),
      map_value(lines, :added, []),
      map_value(lines, :removed, []),
      map_value(lines, :modified, [])
    }
  end

  defp map_value(map, key, default) do
    Map.get(map, key) || Map.get(map, to_string(key)) || default
  end

  defp diff_has_changes?(fields, added_lines, removed_lines, modified_lines) do
    fields != [] or line_changes?(added_lines, removed_lines, modified_lines)
  end

  defp line_changes?(added_lines, removed_lines, modified_lines) do
    added_lines != [] or removed_lines != [] or modified_lines != []
  end

  defp format_relative_time(nil), do: ""

  defp format_relative_time(timestamp) do
    now = DateTime.utc_now()
    diff = DateTime.diff(now, timestamp, :second)

    cond do
      diff < 60 -> "just now"
      diff < 3600 -> "#{div(diff, 60)}m ago"
      diff < 86_400 -> "#{div(diff, 3600)}h ago"
      diff < 604_800 -> "#{div(diff, 86_400)}d ago"
      true -> Calendar.strftime(timestamp, "%b %d, %Y")
    end
  end

  defp format_full_timestamp(nil), do: ""

  defp format_full_timestamp(%DateTime{} = dt),
    do: Calendar.strftime(dt, "%b %d, %Y %I:%M:%S %p UTC")

  defp format_full_timestamp(_timestamp), do: ""

  defp format_change_value(%{"from" => from, "to" => to}) do
    assigns = %{from: format_display_value(from), to: format_display_value(to)}

    ~H"""
    <span class="text-error/70 line-through">{@from}</span>
    <span class="text-base-content/40 mx-1">&rarr;</span>
    <span class="text-success">{@to}</span>
    """
  end

  defp format_change_value(value), do: format_display_value(value)

  # Older audit summaries end in a shortened UUID and duplicate the actor and action.
  # Keep user-written summaries and real document numbers intact.
  defp audit_summary(%{resource_type: type, action: action}, summary)
       when is_binary(summary) and is_binary(type) and is_binary(action) do
    last = summary |> String.split() |> List.last()

    cond do
      is_nil(last) or DocumentReference.visible(last) != nil -> summary
      String.starts_with?(action, "#{type}.ingest") -> "#{humanize_field(type)} recorded"
      true -> String.replace_suffix(summary, " " <> last, "")
    end
  end

  defp audit_summary(_event, summary), do: summary

  defp build_change_summary(version) do
    changes = Map.get(version, :changes) || Map.get(version, "changes") || %{}
    currency = changes["currency"] || Map.get(version, :currency)

    changes
    |> field_change_summaries()
    |> append_line_count_summary(changes["counts"] || %{})
    |> append_total_delta_summary(changes["total_delta"], currency)
    |> initial_version_summary(version)
  end

  defp field_change_summaries(changes) do
    changes
    |> Map.get("field_changes", [])
    |> Enum.map(fn change ->
      field = humanize_field(change["field"])
      old_val = change["old"] || "-"
      new_val = change["new"] || "-"
      "#{field}: #{old_val} -> #{new_val}"
    end)
  end

  defp append_line_count_summary(lines, counts) do
    line_parts =
      []
      |> maybe_append(counts["lines_added"], "added")
      |> maybe_append(counts["lines_removed"], "removed")
      |> maybe_append(counts["lines_modified"], "modified")

    if line_parts == [], do: lines, else: lines ++ [Enum.join(line_parts, ", ")]
  end

  defp append_total_delta_summary(lines, nil, _currency), do: lines
  defp append_total_delta_summary(lines, "0", _currency), do: lines
  defp append_total_delta_summary(lines, "0.00", _currency), do: lines

  defp append_total_delta_summary(lines, total_delta, _currency) when total_delta == 0,
    do: lines

  defp append_total_delta_summary(lines, total_delta, currency) do
    delta = parse_delta(total_delta)
    lines ++ ["Total #{format_delta(delta, currency)}"]
  end

  defp initial_version_summary([], version) do
    if is_nil(Map.get(version, :parent_version_id)), do: created_with_amount(version), else: []
  end

  defp initial_version_summary(lines, _version), do: lines

  defp created_with_amount(version) do
    case format_amount(version) do
      "" -> []
      amount -> ["Created with #{amount}"]
    end
  end

  defp maybe_append(parts, nil, _label), do: parts
  defp maybe_append(parts, 0, _label), do: parts

  defp maybe_append(parts, count, label) when count > 0 do
    noun = if count == 1, do: "line", else: "lines"
    parts ++ ["#{count} #{noun} #{label}"]
  end

  defp maybe_append(parts, _count, _label), do: parts

  defp humanize_version_type(type) do
    case to_string(type) do
      "initial" -> "Created"
      "update" -> "Updated"
      "correction" -> "Corrected"
      "tombstone" -> "Deleted"
      other -> String.capitalize(other)
    end
  end

  defp format_amount(version) do
    total = Map.get(version, :total_amount) || Map.get(version, "total_amount")

    case total do
      nil ->
        ""

      %Decimal{} = decimal ->
        Formatting.format_currency(decimal, Map.get(version, :currency))

      amount ->
        Formatting.format_currency(amount, Map.get(version, :currency))
    end
  end

  defp line_description(line) do
    line[:description] || line["description"] || line[:sku] || line["sku"] || "Line item"
  end

  defp line_amount(line) do
    case line[:amount] || line["amount"] do
      nil -> ""
      amount -> "#{amount}"
    end
  end

  defp line_label(line) do
    line[:line_ref] || line["line_ref"] || line[:line_number] || line["line_number"] || "?"
  end

  defp parse_delta(delta) when is_binary(delta) do
    case Decimal.parse(delta) do
      {decimal, ""} -> Decimal.to_float(decimal)
      _other -> 0.0
    end
  end

  defp parse_delta(delta) when is_number(delta), do: delta
  defp parse_delta(_delta), do: 0.0

  defp format_delta(delta, currency) when delta > 0, do: "+#{format_currency(delta, currency)}"
  defp format_delta(delta, currency) when delta < 0, do: format_currency(delta, currency)
  defp format_delta(_delta, currency), do: format_currency(0, currency)

  defp format_currency(amount, nil), do: format_number(amount)
  defp format_currency(amount, ""), do: format_number(amount)

  defp format_currency(amount, currency) do
    symbol = currency_symbol(currency)
    "#{symbol}#{format_number(abs(amount))}"
  end

  defp format_number(num) when is_float(num), do: :erlang.float_to_binary(num, decimals: 2)
  defp format_number(num), do: "#{num}"

  defp currency_symbol("USD"), do: "$"
  defp currency_symbol("EUR"), do: "EUR "
  defp currency_symbol("GBP"), do: "GBP "
  defp currency_symbol("JPY"), do: "JPY "
  defp currency_symbol("CAD"), do: "CA$"
  defp currency_symbol("AUD"), do: "A$"
  defp currency_symbol(currency), do: "#{currency} "

  defp format_display_value(nil), do: "-"
  defp format_display_value("nil"), do: "-"
  defp format_display_value(""), do: "-"

  defp format_display_value("~U[" <> _ = timestamp) do
    case DateTime.from_iso8601(String.trim_trailing(String.trim_leading(timestamp, "~U["), "]")) do
      {:ok, dt, _offset} -> Calendar.strftime(dt, "%b %d, %Y %I:%M %p")
      _other -> timestamp
    end
  end

  defp format_display_value(value) when is_binary(value) do
    value |> String.replace("_", " ") |> String.capitalize()
  end

  defp format_display_value(value) when is_number(value), do: to_string(value)
  defp format_display_value(value) when is_boolean(value), do: to_string(value)
  defp format_display_value(value), do: inspect(value)

  defp humanize_field(field) when is_binary(field) do
    field
    |> String.replace("_", " ")
    |> String.split()
    |> Enum.map_join(" ", &String.capitalize/1)
  end

  defp humanize_field(field), do: to_string(field)
end
