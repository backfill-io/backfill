# Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

defmodule BackfillWeb.ListPage do
  @moduledoc """
  Macro that generates ~33 common `handle_event/3` handlers for list page LiveViews.

  Uses `@before_compile` to inject a catch-all `handle_event/3` at the END of the module,
  so user-defined handlers always take priority via Elixir's pattern-match ordering.

  ## Usage

      @saved_views_config %{
        scope: :vendors,
        base_path: "/vendors",
        filter_keys: %{"search" => :search, "source" => :source}
      }

      use BackfillWeb.ListPage,
        config_module: VendorListConfig,
        resource_name: :vendors,
        load_fn: :load_vendors,
        push_url_fn: :push_url_params,
        select_fn: :select_vendor,
        clear_fn: :clear_selection,
        saved_views: @saved_views_config

  ## Options

  - `:config_module` - ListViewConfig module (required)
  - `:resource_name` - Atom like `:vendors` (required)
  - `:load_fn` - Name of private data loading function (required)
  - `:push_url_fn` - Name of private URL push function (required)
  - `:select_fn` - Name of private select function `fn(socket, id) -> socket` (required)
  - `:clear_fn` - Name of private clear function `fn(socket) -> socket` (required)
  - `:saved_views` - Saved views config map (required)
  - `:selected_record_key` - Atom for selected record assign (default: derived from resource_name)
  - `:load_detail_fn` - Name of private detail loading function, or `{Module, :function}` tuple.
    When provided, generates default `select_fn/2` and `clear_fn/1` implementations. (optional)
  - `:id_filters` - URL parameter to socket assign mappings shared by URL parsing and patches
  - `:push_url_replace` - Whether to use `replace: true` on push_patch in push_url_fn (default: false)
  """

  alias BackfillWeb.Helpers.ListPage.{
    BulkActions,
    Events,
    Pagination,
    Parsing,
    SavedViews,
    Selection,
    State,
    UrlState
  }

  alias BackfillWeb.InboxKeyboard
  alias Phoenix.Component
  alias Plug.Conn.Query

  defmacro __using__(opts) do
    config_module = Keyword.fetch!(opts, :config_module)
    resource_name = Keyword.fetch!(opts, :resource_name)
    load_fn = Keyword.fetch!(opts, :load_fn)
    push_url_fn = Keyword.fetch!(opts, :push_url_fn)
    select_fn = Keyword.fetch!(opts, :select_fn)
    clear_fn = Keyword.fetch!(opts, :clear_fn)
    saved_views = Keyword.fetch!(opts, :saved_views)
    load_detail_fn = Keyword.get(opts, :load_detail_fn)
    push_url_replace = Keyword.get(opts, :push_url_replace, false)
    id_filters = Keyword.get(opts, :id_filters, [])
    contract = Keyword.get(opts, :contract)

    selected_record_key =
      Keyword.get_lazy(opts, :selected_record_key, fn ->
        resource_name
        |> Atom.to_string()
        |> String.trim_trailing("s")
        |> then(&String.to_atom("selected_#{&1}"))
      end)

    quote do
      # Store config in module attributes for @before_compile
      @_lp_config_module unquote(config_module)
      @_lp_id_filters unquote(id_filters)
      @_lp_resource_name unquote(resource_name)
      @_lp_load_fn unquote(load_fn)
      @_lp_push_url_fn unquote(push_url_fn)
      @_lp_select_fn unquote(select_fn)
      @_lp_clear_fn unquote(clear_fn)
      @_lp_saved_views_config unquote(saved_views)
      @_lp_selected_record_key unquote(selected_record_key)
      @_lp_load_detail_fn unquote(Macro.escape(load_detail_fn))
      @_lp_push_url_replace unquote(push_url_replace)
      @_lp_contract unquote(contract)
      @_lp_base_path @_lp_saved_views_config[:base_path]

      @_lp_selection_opts [
        selected_record_key: unquote(selected_record_key),
        on_close_detail: &__MODULE__.__lp_push_url_after_close__/1
      ]

      @doc "Restore configured filters, sorting and visible columns from the list URL."
      def __lp_parse_url_params__(socket, params),
        do:
          UrlState.parse_list_params(
            socket,
            params,
            @_lp_config_module,
            @filter_spec,
            @_lp_id_filters
          )

      @doc "Load the list for the current URL, reusing rows only when its query is unchanged."
      def __lp_ensure_list_loaded__(
            socket,
            params,
            parse_url_params_fn \\ &__lp_parse_url_params__/2
          ) do
        State.load(
          socket,
          params,
          parse_url_params_fn,
          fn socket -> unquote(load_fn)(socket) end,
          resource_name: unquote(resource_name),
          filter_spec: @filter_spec
        )
      end

      # Imports needed by generated code
      import BulkActions
      import Pagination

      import Selection,
        only: [toggle_selection: 3, toggle_select_all: 3]

      import InboxKeyboard

      @before_compile BackfillWeb.ListPage
    end
  end

  defmacro __before_compile__(env) do
    opts = %{
      config_module: Module.get_attribute(env.module, :_lp_config_module),
      resource_name: Module.get_attribute(env.module, :_lp_resource_name),
      load_fn: Module.get_attribute(env.module, :_lp_load_fn),
      push_url_fn: Module.get_attribute(env.module, :_lp_push_url_fn),
      select_fn: Module.get_attribute(env.module, :_lp_select_fn),
      clear_fn: Module.get_attribute(env.module, :_lp_clear_fn),
      load_detail_fn: Module.get_attribute(env.module, :_lp_load_detail_fn),
      selected_record_key: Module.get_attribute(env.module, :_lp_selected_record_key),
      base_path: Module.get_attribute(env.module, :_lp_base_path),
      push_url_replace: Module.get_attribute(env.module, :_lp_push_url_replace),
      contract: Module.get_attribute(env.module, :_lp_contract)
    }

    handlers = [
      query_events(opts),
      display_events(),
      column_events(opts),
      pagination_events(opts),
      selection_events(opts),
      bulk_events(opts),
      keyboard_events(opts),
      saved_view_events(),
      export_event(opts.contract)
    ]

    quote do
      unquote(shared_helpers(opts))
      unquote(keyboard_helpers(opts))

      # User-defined event handlers precede this generated fallback.
      @impl true
      def handle_event(event, params, socket), do: __lp_dispatch__(event, params, socket)

      unquote_splicing(handlers)

      defp __lp_dispatch__(event, _params, socket) do
        require Logger
        Logger.warning("Unhandled ListPage event: #{inspect(event)}")
        {:noreply, socket}
      end

      unquote(export_info_handler(opts.contract))
      unquote(filter_info_handler(opts))
      unquote_splicing(__default_helpers__(env, opts))
    end
  end

  defp shared_helpers(opts) do
    push_url_fn = opts.push_url_fn

    quote do
      # Public callback for Selection helper — pushes URL params after detail pane close
      @doc "Patch the URL after closing the selected record."
      def __lp_push_url_after_close__(socket) do
        unquote(push_url_fn)(socket)
      end

      # Private helper for loading saved views (called from mount)
      defp load_saved_views(socket) do
        SavedViews.load_saved_views(socket, @_lp_saved_views_config)
      end

      # Private helper for toggling shortcuts
      defp __lp_toggle_shortcuts__(socket) do
        Component.assign(socket, :show_shortcuts, !socket.assigns.show_shortcuts)
      end
    end
  end

  defp query_events(opts) do
    push_url_fn = opts.push_url_fn

    quote do
      defp __lp_dispatch__("sort_change", %{"field" => field}, socket) do
        Events.sort_change(
          socket,
          field,
          fn s -> unquote(push_url_fn)(s) end
        )
      end

      defp __lp_dispatch__("change_sort", params, socket) do
        Events.change_sort(
          socket,
          params,
          fn s -> unquote(push_url_fn)(s) end
        )
      end

      defp __lp_dispatch__("change_group", params, socket) do
        Events.change_group(
          socket,
          params,
          fn s -> unquote(push_url_fn)(s) end
        )
      end

      defp __lp_dispatch__("apply_group_sort", params, socket) do
        Events.apply_group_sort(
          socket,
          params,
          fn s -> unquote(push_url_fn)(s) end
        )
      end
    end
  end

  defp display_events do
    quote do
      defp __lp_dispatch__("toggle_group_sort_popover", _params, socket) do
        Events.toggle_group_sort_popover(socket)
      end

      defp __lp_dispatch__("close_group_sort_popover", _params, socket) do
        Events.close_group_sort_popover(socket)
      end

      defp __lp_dispatch__("toggle_group", params, socket) do
        Events.toggle_group(socket, params)
      end

      defp __lp_dispatch__("toggle_column_picker", _params, socket) do
        Events.toggle_column_picker(socket)
      end

      defp __lp_dispatch__("close_column_picker", _params, socket) do
        Events.close_column_picker(socket)
      end

      defp __lp_dispatch__("toggle_detail_expand", _params, socket) do
        Events.toggle_detail_expand(socket)
      end

      defp __lp_dispatch__("change_tab", params, socket) do
        Events.change_tab(socket, params)
      end
    end
  end

  defp column_events(opts) do
    config_module = opts.config_module
    push_url_fn = opts.push_url_fn

    quote do
      defp __lp_dispatch__("toggle_column", params, socket) do
        Events.toggle_column(
          socket,
          params,
          fn s -> unquote(push_url_fn)(s) end
        )
      end

      defp __lp_dispatch__("reset_columns", _params, socket) do
        Events.reset_columns(
          socket,
          unquote(config_module),
          fn s -> unquote(push_url_fn)(s) end
        )
      end

      defp __lp_dispatch__("show_all_columns", _params, socket) do
        Events.show_all_columns(
          socket,
          unquote(config_module),
          fn s -> unquote(push_url_fn)(s) end
        )
      end
    end
  end

  defp pagination_events(opts) do
    push_url_fn = opts.push_url_fn

    quote do
      defp __lp_dispatch__("change_page", %{"page" => page}, socket) do
        {:noreply,
         socket
         |> change_page(page)
         |> unquote(push_url_fn)()}
      end

      defp __lp_dispatch__("next_page", _params, socket) do
        {:noreply,
         socket
         |> next_page()
         |> unquote(push_url_fn)()}
      end

      defp __lp_dispatch__("prev_page", _params, socket) do
        {:noreply,
         socket
         |> prev_page()
         |> unquote(push_url_fn)()}
      end

      defp __lp_dispatch__("change_per_page", %{"per_page" => per_page}, socket) do
        per_page = String.to_integer(per_page)

        socket =
          socket
          |> Component.assign(:per_page, per_page)
          |> Component.assign(:page, 1)

        {:noreply, unquote(push_url_fn)(socket)}
      end
    end
  end

  defp selection_events(opts) do
    resource_name = opts.resource_name

    quote do
      defp __lp_dispatch__("select_record", %{"id" => id}, socket),
        do: {:noreply, unquote(opts.select_fn)(socket, id)}

      defp __lp_dispatch__("close_detail", _params, socket),
        do: {:noreply, unquote(opts.clear_fn)(socket)}

      defp __lp_dispatch__("toggle_select", %{"id" => id}, socket) do
        {:noreply, toggle_selection(socket, id, @_lp_selection_opts)}
      end

      defp __lp_dispatch__("select_all", _params, socket) do
        all_ids =
          socket.assigns
          |> Map.get(unquote(resource_name), [])
          |> Enum.map(&to_string(&1.id))

        {:noreply, toggle_select_all(socket, all_ids, @_lp_selection_opts)}
      end

      defp __lp_dispatch__("clear_selection", _params, socket) do
        {:noreply,
         socket
         |> Selection.clear_selection()
         |> cancel_bulk_action()}
      end
    end
  end

  defp bulk_events(opts) do
    config_module = opts.config_module
    resource_name = opts.resource_name

    quote do
      defp __lp_dispatch__("bulk_action:" <> action_id, _params, socket) do
        {:noreply,
         open_bulk_modal(socket, action_id,
           records_key: unquote(resource_name),
           actions: unquote(config_module).bulk_actions(),
           execute_fn: &execute_bulk_action/3
         )}
      end

      defp __lp_dispatch__("confirm_bulk_action", _params, socket) do
        {:noreply, confirm_bulk_action(socket, &execute_bulk_action/3)}
      end

      defp __lp_dispatch__("cancel_bulk_action", _params, socket) do
        {:noreply, cancel_bulk_action(socket)}
      end
    end
  end

  defp keyboard_events(opts) do
    resource_name = opts.resource_name
    select_fn = opts.select_fn
    clear_fn = opts.clear_fn

    quote do
      defp __lp_dispatch__("list_keydown", %{"key" => "ArrowLeft"}, socket) do
        {:noreply,
         socket
         |> prev_page()
         |> __lp_load_page__()
         |> __lp_select_first_record__()}
      end

      defp __lp_dispatch__("list_keydown", %{"key" => "ArrowRight"}, socket) do
        {:noreply,
         socket
         |> next_page()
         |> __lp_load_page__()
         |> __lp_select_first_record__()}
      end

      defp __lp_dispatch__("inbox_keydown", params, socket) do
        handle_inbox_keydown(socket, params,
          items: Map.get(socket.assigns, unquote(resource_name), []),
          selected_id: socket.assigns.selected_id,
          on_select: fn socket, id -> unquote(select_fn)(socket, id) end,
          on_clear: fn socket -> unquote(clear_fn)(socket) end,
          on_toggle_shortcuts: &__lp_toggle_shortcuts__/1
        )
      end

      defp __lp_dispatch__("list_keydown", params, socket) do
        handle_detail_keydown(socket, params,
          items: Map.get(socket.assigns, unquote(resource_name), []),
          selected_id: socket.assigns.selected_id,
          on_select: fn socket, id -> unquote(select_fn)(socket, id) end,
          on_clear: fn socket -> unquote(clear_fn)(socket) end
        )
      end

      defp __lp_dispatch__("toggle_shortcuts", _params, socket) do
        {:noreply, __lp_toggle_shortcuts__(socket)}
      end
    end
  end

  defp keyboard_helpers(opts) do
    resource_name = opts.resource_name
    load_fn = opts.load_fn
    select_fn = opts.select_fn
    clear_fn = opts.clear_fn

    quote do
      defp __lp_select_first_record__(socket) do
        case Map.get(socket.assigns, unquote(resource_name), []) do
          [first | _] -> unquote(select_fn)(socket, first.id)
          [] -> unquote(clear_fn)(socket)
        end
      end

      defp __lp_load_page__(socket) do
        State.reload(
          socket,
          fn socket -> unquote(load_fn)(socket) end,
          unquote(resource_name)
        )
      end
    end
  end

  defp saved_view_events do
    quote do
      defp __lp_dispatch__("load_saved_view", params, socket) do
        {:noreply,
         SavedViews.load_saved_view(
           socket,
           params,
           @_lp_saved_views_config
         )}
      end

      defp __lp_dispatch__("clear_saved_view", _params, socket) do
        {:noreply,
         socket
         |> Component.assign(:selected_view_id, nil)
         |> push_patch(to: @_lp_saved_views_config.base_path)}
      end

      defp __lp_dispatch__("open_save_view_modal", _params, socket) do
        {:noreply, Component.assign(socket, :show_save_modal, true)}
      end

      defp __lp_dispatch__("close_save_view_modal", _params, socket) do
        {:noreply, Component.assign(socket, :show_save_modal, false)}
      end

      defp __lp_dispatch__("save_current_view", params, socket) do
        {:noreply,
         SavedViews.save_current_view(
           socket,
           params,
           @_lp_saved_views_config
         )}
      end

      defp __lp_dispatch__("delete_saved_view", params, socket) do
        {:noreply,
         SavedViews.delete_saved_view(
           socket,
           params,
           @_lp_saved_views_config
         )}
      end
    end
  end

  defp export_event(contract) when contract in [nil, false] do
    quote do
      defp __lp_dispatch__("export_csv", _params, socket), do: {:noreply, socket}
    end
  end

  defp export_event(contract) do
    quote do
      defp __lp_dispatch__("export_csv", _params, socket) do
        Events.export_csv(socket, unquote(contract), @_lp_id_filters, &build_export_query/1)
      end
    end
  end

  defp export_info_handler(contract) when contract in [nil, false], do: nil

  defp export_info_handler(_contract) do
    quote do
      @impl true
      def handle_info({:csv_export, topic, result}, socket) do
        Events.export_finished(socket, topic, result)
      end
    end
  end

  defp filter_info_handler(opts) do
    push_url_fn = opts.push_url_fn
    selected_record_key = opts.selected_record_key

    quote do
      @impl true
      def handle_info({"filter_change", params}, socket) do
        __lp_handle_filter_info__(params, socket)
      end

      defp __lp_handle_filter_info__(params, socket) do
        filters =
          Enum.into(@filter_spec, %{}, fn
            {key, {_url_param, :date}} ->
              case params[to_string(key)] do
                nil -> {key, socket.assigns.filters[key]}
                "" -> {key, nil}
                val -> {key, Parsing.parse_date(val)}
              end

            {key, _url_param} ->
              case params[to_string(key)] do
                nil -> {key, socket.assigns.filters[key]}
                "" -> {key, nil}
                val -> {key, val}
              end
          end)

        socket =
          socket
          |> Component.assign(:filters, filters)
          |> Component.assign(:page, 1)
          |> Component.assign(:selected_id, nil)
          |> Component.assign(unquote(selected_record_key), nil)
          |> unquote(push_url_fn)()

        {:noreply, socket}
      end
    end
  end

  # Builds default implementations for push_url_params, select, clear_selection,
  # and execute_bulk_action. Skips any that the module already defines.
  defp __default_helpers__(env, opts) do
    [
      __default_push_url__(env, opts),
      __default_select__(env, opts),
      __default_clear__(env, opts),
      __default_bulk_action__(env),
      __default_export_query__(env, opts)
    ]
    |> Enum.reject(&is_nil/1)
  end

  defp __default_push_url__(env, opts) do
    unless Module.defines?(env.module, {opts.push_url_fn, 1}, :defp) do
      push_url_fn = opts.push_url_fn
      config_module = opts.config_module
      base_path = opts.base_path

      push_patch_call =
        if opts.push_url_replace do
          quote do: push_patch(socket, to: path, replace: true)
        else
          quote do: push_patch(socket, to: path)
        end

      quote do
        defp unquote(push_url_fn)(socket) do
          params =
            UrlState.build_list_params(
              socket,
              unquote(config_module),
              @filter_spec
            )

          params =
            Enum.reduce(@_lp_id_filters, params, fn {param, key}, acc ->
              Backfill.MapUtils.maybe_put(acc, Atom.to_string(param), socket.assigns[key])
            end)

          selected_id = socket.assigns.selected_id

          base =
            if selected_id,
              do: unquote(base_path) <> "/#{selected_id}",
              else: unquote(base_path)

          path =
            if params == %{},
              do: base,
              else: base <> "?" <> Query.encode(params)

          unquote(push_patch_call)
        end
      end
    end
  end

  defp __default_select__(env, opts) do
    load_detail_fn = opts.load_detail_fn
    select_fn = opts.select_fn

    if load_detail_fn && !Module.defines?(env.module, {select_fn, 2}, :defp) do
      push_url_fn = opts.push_url_fn

      quote do
        defp unquote(select_fn)(socket, id) do
          socket
          |> Component.assign(:selected_id, id)
          |> unquote(push_url_fn)()
        end
      end
    end
  end

  defp __default_clear__(env, opts) do
    unless Module.defines?(env.module, {opts.clear_fn, 1}, :defp) do
      clear_fn = opts.clear_fn
      push_url_fn = opts.push_url_fn
      selected_record_key = opts.selected_record_key

      quote do
        defp unquote(clear_fn)(socket) do
          socket
          |> Component.assign(:selected_id, nil)
          |> Component.assign(unquote(selected_record_key), nil)
          |> unquote(push_url_fn)()
        end
      end
    end
  end

  defp __default_bulk_action__(env) do
    unless Module.defines?(env.module, {:execute_bulk_action, 3}, :defp) do
      quote do
        defp execute_bulk_action(socket, _action, _records), do: socket
      end
    end
  end

  defp __default_export_query__(env, opts) do
    contract = opts[:contract]

    if contract && !Module.defines?(env.module, {:build_export_query, 1}, :defp) do
      quote do
        defp build_export_query(_socket) do
          raise "#{__MODULE__} must define build_export_query/1 when using contract: option"
        end
      end
    end
  end
end
