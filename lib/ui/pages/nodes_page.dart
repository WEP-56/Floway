import 'package:flutter/material.dart';

import '../design/motion.dart';
import '../design/theme_scope.dart';
import '../icons/flvp_icon.dart';
import '../store/design_store.dart';
import '../store/models.dart';
import '../store/store_scope.dart';
import '../widgets/data_display.dart';
import '../widgets/feedback.dart';
import '../widgets/ripple.dart';
import '../widgets/surfaces.dart';

const _all = '全部';

/// pages/Nodes.tsx
class FlvpNodesPage extends StatefulWidget {
  const FlvpNodesPage({super.key, required this.platform});

  final FlvpPlatform platform;

  @override
  State<FlvpNodesPage> createState() => _FlvpNodesPageState();
}

class _FlvpNodesPageState extends State<FlvpNodesPage> {
  final TextEditingController _query = TextEditingController();
  String _group = _all;
  FlvpDesignStore? _rowStore;
  final _rows = <String, ({Record inputs, Widget widget})>{};

  @override
  void dispose() {
    _query.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final store = FlvpStoreScope.of(context);
    final colors = FlvpThemeScope.colorsOf(context);
    final mobile = widget.platform == FlvpPlatform.mobile;
    if (_group != _all && !store.policyGroups.any((g) => g.id == _group)) {
      _group = _all;
    }
    final selectedGroup = store.policyGroups
        .where((g) => g.id == _group)
        .firstOrNull;
    final keyword = _query.text.trim().toLowerCase();
    final availableNodes = selectedGroup == null
        ? store.nodes
        : [
            for (final member in selectedGroup.members.entries)
              store.nodes.where((n) => n.id == member.key).firstOrNull ??
                  NodeInfo(
                    id: member.key,
                    name: member.value,
                    sub: selectedGroup.name,
                    proto: member.key.startsWith('builtin:') ? '内置' : '策略组',
                    region: '',
                  ),
          ];
    final visible = availableNodes
        .where(
          (n) =>
              keyword.isEmpty ||
              n.name.toLowerCase().contains(keyword) ||
              n.proto.toLowerCase().contains(keyword),
        )
        .toList();
    final groups = <String, List<NodeInfo>>{
      if (visible.isNotEmpty) selectedGroup?.name ?? '当前配置': visible,
    };
    final chips = [
      FlvpChip(
        label: '全部节点',
        selected: _group == _all,
        onTap: () => setState(() => _group = _all),
      ),
      for (final group in store.policyGroups)
        FlvpChip(
          label: group.name,
          selected: _group == group.id,
          onTap: () => setState(() => _group = group.id),
        ),
    ];
    final search = _SearchBar(
      controller: _query,
      onChanged: (_) => setState(() {}),
      width: mobile ? null : 300,
    );

    return LayoutBuilder(
      builder: (context, constraints) {
        final twoColumns = !mobile && constraints.maxWidth >= 768;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 20,
          children: [
            if (selectedGroup != null && selectedGroup.type != 'select')
              Text(
                '${selectedGroup.type} · 内核自动选择',
                style: flvpText(12, color: colors.ink3),
              ),
            if (mobile)
              Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: 12,
                children: [
                  search,
                  // `-mx-4 overflow-x-auto px-4`: the chip strip bleeds into
                  // the page gutter and scrolls edge to edge.
                  SizedBox(
                    height: 32,
                    child: OverflowBox(
                      alignment: Alignment.centerLeft,
                      minWidth: constraints.maxWidth + 32,
                      maxWidth: constraints.maxWidth + 32,
                      child: Transform.translate(
                        offset: const Offset(-16, 0),
                        child: ScrollConfiguration(
                          behavior: ScrollConfiguration.of(context)
                              .copyWith(scrollbars: false),
                          child: SingleChildScrollView(
                            scrollDirection: Axis.horizontal,
                            padding: const EdgeInsets.symmetric(horizontal: 16),
                            child: Row(spacing: 8, children: chips),
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              )
            else
              Wrap(
                crossAxisAlignment: WrapCrossAlignment.center,
                spacing: 12,
                runSpacing: 12,
                children: [
                  search,
                  Wrap(spacing: 8, runSpacing: 8, children: chips),
                ],
              ),
            if (store.testing) const FlvpWavyProgress(),
            if (groups.isEmpty)
              FlvpCard(
                padding: const EdgeInsets.symmetric(vertical: 56),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  spacing: 12,
                  children: [
                    FlvpIcon('Search', size: 26, color: colors.ink3),
                    Text(
                      '没有找到匹配的节点',
                      style: flvpText(
                        13.5,
                        weight: FontWeight.w400,
                        color: colors.ink3,
                      ),
                    ),
                  ],
                ),
              ),
            for (final entry in groups.entries)
              Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  FlvpSectionLabel(
                    title: entry.key,
                    trailing: Text(
                      '${entry.value.length} 个节点',
                      style: flvpText(12, color: colors.ink3),
                    ),
                  ),
                  FlvpCard(
                    padding: const EdgeInsets.all(6),
                    child: _nodeGrid(store, entry.value, twoColumns),
                  ),
                ],
              ),
          ],
        );
      },
    );
  }

  Widget _nodeGrid(
    FlvpDesignStore store,
    List<NodeInfo> nodes,
    bool twoColumns,
  ) {
    final group = store.policyGroups.where((g) => g.id == _group).firstOrNull;
    if (!identical(_rowStore, store)) {
      _rowStore = store;
      _rows.clear();
    }
    final visibleIds = nodes.map((n) => n.id).toSet();
    _rows.removeWhere((id, _) => !visibleIds.contains(id));
    final testable = store.nodes
        .where((n) => n.proto != 'DIRECT')
        .map((n) => n.id)
        .toSet();
    Widget row(NodeInfo node) {
      final selected = node.id == (group?.selectedId ?? store.selectedNodeId);
      final switching =
          selected &&
          (group == null
              ? store.pendingNodeId != null
              : store.groupSelectionPending(group.id));
      final testing = store.testingNodeIds.contains(node.id);
      final canTest = (!store.testing || testing) && testable.contains(node.id);
      final canSelect = group == null || group.type == 'select';
      final inputs = (
        node.name,
        node.proto,
        node.region,
        node.latency,
        selected,
        switching,
        testing,
        canTest,
        canSelect,
        group?.id,
      );
      final cached = _rows[node.id];
      if (cached?.inputs == inputs) return cached!.widget;
      // Only changed rows rebuild on selection, polling or latency updates.
      // Theme dependencies still rebuild normally through the inherited scope.
      final widget = _NodeRow(
        node: node,
        selected: selected,
        switching: switching,
        testing: testing,
        onTest: canTest ? () => store.testNode(node.id) : null,
        onSelect: group == null
            ? () => store.selectNode(node.id)
            : group.type == 'select'
            ? () => store.selectGroupMember(group.id, node.id)
            : null,
      );
      _rows[node.id] = (inputs: inputs, widget: widget);
      return widget;
    }

    // `@3xl:grid-cols-2 @3xl:[&>:only-child]:col-span-2`, gap-0.5.
    if (!twoColumns || nodes.length < 2) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 2,
        children: [for (final node in nodes) row(node)],
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 2,
      children: [
        for (var i = 0; i < nodes.length; i += 2)
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: 2,
            children: [
              Expanded(child: row(nodes[i])),
              Expanded(
                child: i + 1 < nodes.length
                    ? row(nodes[i + 1])
                    : const SizedBox.shrink(),
              ),
            ],
          ),
      ],
    );
  }
}

class _SearchBar extends StatefulWidget {
  const _SearchBar({
    required this.controller,
    required this.onChanged,
    this.width,
  });

  final TextEditingController controller;
  final ValueChanged<String> onChanged;
  final double? width;

  @override
  State<_SearchBar> createState() => _SearchBarState();
}

class _SearchBarState extends State<_SearchBar> {
  final FocusNode _focus = FocusNode();

  @override
  void dispose() {
    _focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colors = FlvpThemeScope.colorsOf(context);
    return AnimatedBuilder(
      animation: Listenable.merge([_focus, widget.controller]),
      builder: (context, _) => AnimatedContainer(
        duration: FlvpMotion.control,
        width: widget.width,
        height: 48,
        padding: const EdgeInsets.only(left: 16, right: 6),
        decoration: BoxDecoration(
          color: colors.surf2,
          borderRadius: BorderRadius.circular(999),
        ),
        foregroundDecoration: BoxDecoration(
          borderRadius: BorderRadius.circular(999),
          border: Border.all(
            color: _focus.hasFocus ? colors.primary : const Color(0x00000000),
            width: 2,
          ),
        ),
        child: Row(
          children: [
            FlvpIcon('Search', size: 18, color: colors.ink2),
            const SizedBox(width: 12),
            Expanded(
              child: TextField(
                controller: widget.controller,
                focusNode: _focus,
                onChanged: widget.onChanged,
                maxLines: 1,
                cursorColor: colors.primary,
                style: flvpText(14, weight: FontWeight.w400, color: colors.ink),
                decoration: InputDecoration(
                  isCollapsed: true,
                  border: InputBorder.none,
                  hintText: '搜索节点或协议',
                  hintStyle: flvpText(
                    14,
                    weight: FontWeight.w400,
                    color: colors.ink3,
                  ),
                ),
              ),
            ),
            if (widget.controller.text.isNotEmpty)
              FlvpHover(
                builder: (context, hovered) => GestureDetector(
                  onTap: () {
                    widget.controller.clear();
                    widget.onChanged('');
                  },
                  child: Semantics(
                    button: true,
                    label: '清除',
                    child: AnimatedContainer(
                      duration: FlvpMotion.hover,
                      width: 36,
                      height: 36,
                      alignment: Alignment.center,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: hovered
                            ? colors.inkLayer()
                            : const Color(0x00000000),
                      ),
                      child: FlvpIcon('X', size: 16, color: colors.ink2),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _NodeRow extends StatelessWidget {
  const _NodeRow({
    required this.node,
    required this.selected,
    required this.testing,
    this.switching = false,
    this.onTest,
    required this.onSelect,
  });

  final NodeInfo node;
  final bool selected;
  final bool testing;
  final bool switching;
  final VoidCallback? onTest;
  final VoidCallback? onSelect;

  @override
  Widget build(BuildContext context) {
    final colors = FlvpThemeScope.colorsOf(context);
    final special = switch (node.id) {
      'auto' => 'Zap',
      'home' => 'House',
      'office' => 'Building2',
      _ => null,
    };
    return FlvpHover(
      builder: (context, hovered) => FlvpRipple(
        color: selected ? colors.onpcontainer : colors.ink,
        borderRadius: BorderRadius.circular(18),
        child: GestureDetector(
          onTap: onSelect,
          child: AnimatedContainer(
            duration: FlvpMotion.shape,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            decoration: BoxDecoration(
              color: selected
                  ? colors.pcontainer
                  : (hovered ? colors.inkHover() : const Color(0x00000000)),
              borderRadius: BorderRadius.circular(18),
            ),
            child: Row(
              spacing: 14,
              children: [
                AnimatedContainer(
                  duration: FlvpMotion.shape,
                  width: 40,
                  height: 40,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    color: selected ? colors.primary : colors.surf2,
                    borderRadius: BorderRadius.circular(14),
                  ),
                  child: special != null
                      ? FlvpIcon(
                          special,
                          size: 17,
                          color: selected ? colors.onprimary : colors.ink2,
                        )
                      : Text(
                          node.region,
                          style: flvpText(
                            12,
                            weight: FontWeight.w700,
                            letterSpacing: 0.3,
                            color: selected ? colors.onprimary : colors.ink2,
                          ),
                        ),
                ),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        node.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: flvpText(
                          14.5,
                          color: selected ? colors.onpcontainer : colors.ink,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        switching ? '${node.proto} · 切换中…' : node.proto,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: flvpText(
                          12.5,
                          weight: FontWeight.w400,
                          color: selected
                              ? colors.onpcontainer.withValues(alpha: 0.75)
                              : colors.ink2,
                        ),
                      ),
                    ],
                  ),
                ),
                if (onTest == null)
                  FlvpLatencyBadge(ms: node.latency, testing: testing)
                else
                  Semantics(
                    button: true,
                    label: testing ? '停止测速 ${node.name}' : '测试延迟 ${node.name}',
                    child: Tooltip(
                      message: testing ? '停止测速' : '测试此节点',
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: onTest,
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            vertical: 12,
                            horizontal: 4,
                          ),
                          child: FlvpLatencyBadge(
                            ms: node.latency,
                            testing: testing,
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
