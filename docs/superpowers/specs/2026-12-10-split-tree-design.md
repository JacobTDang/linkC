# Free-form Split Layouts

**Date:** 2026-12-10
**Status:** Implemented (branch feat/split-tree)
**Replaces:** the fixed grid of `2026-10-12-split-terminals-design.md` and the grid sizes of `2026-10-19-resizable-split-panes-design.md`

## 1. Problem

A project's Split tab forced a template: 2 panes side by side, 3 as two over one, 4 as two over two, and so on (`SplitLayout.rows`). The user could not build their own arrangement, such as one large pane over two side by side, or a tall pane on the left beside two stacked on the right.

## 2. The model (LinkCKit)

`SplitTree` (`Sources/LinkCKit/Terminal/SplitTree.swift`), a pure value:

```swift
indirect enum SplitTree { case leaf(String); case node(axis: SplitAxis, children: [SplitTree], shares: [Double]) }
```

`.horizontal` lays children out left to right, `.vertical` top to bottom. A node holds two or more children, one share each; shares are positive and add up to 1. A node never holds a node that splits the same way.

- `inserting(_:onto:edge:)`: a drop on the left or right edge splits horizontally, top or bottom vertically. The new pane goes on the side it was dropped on. When the target's parent already splits that way, the new pane becomes its sibling; otherwise the target's place becomes a new node of the two. The new pane takes half of the target's share; every other pane keeps its size.
- `pruned(to:)`: only the given panes. A node left with one child gives its place to that child, and a child that splits like its parent joins it. Siblings of a removed pane share its room in the proportions they had.
- `resizing(at:divider:by:length:gap:)`: moves one divider of the node at a path (child indexes from the root). Only its two neighbours change. Each neighbour stops at its `minimumLength`: 120 pt wide and 80 pt tall per pane, summed with the gaps along a node's axis, the largest child across it.
- `evening(at:)`: a node's children back to the same size (a double-click on a divider).
- `grafting(_:keeping:)`: carries the shares of a resized, pruned copy back into the full tree (see §3).

`ProjectSplit` holds `layout: SplitTree?` and `focused`. `members` is the layout's leaves in reading order. `adding` inserts a new terminal, or takes a member out and inserts it again (a move). `removing` and `pruned(keeping:)` prune the tree. `maxPanes`, every `Refusal`, the focus rules, `liveMembers`, `isActive`, `repair`, `project(opening:)` and `showing(...)` are unchanged.

## 3. Members that are not live

The Split tab shows `liveLayout(in:)`, the stored tree pruned to the live members, so a member still relaunching leaves no hole and stays in storage. A divider drag resizes that pruned tree. `resized(_:liveIDs:)` checks that the drag's tree has the shape now on screen (`hasSameShape`), then grafts its shares back: panes not on screen keep their place and their share. A tree of another shape (a pane ended mid-drag) is refused and logged.

## 4. Storage and migration

`ProjectSplit` encodes `members`, `focused` and the tree under a new `layout` key. `members` stays so an older build still reads the split, as its even grid.

Decoding:

- Members are repaired as before: duplicates and members past `maxPanes` are dropped, and a focus outside them moves to the first member. All of this is logged.
- With `layout`: a tree that is unreadable (a node with one child, shares that do not fit, a node in a node that splits the same way) is rebuilt as the even grid of the members. A tree that names a pane twice keeps the first. A tree with panes that are not members loses those panes. A tree that misses a member is rebuilt as the grid. Each repair is logged.
- Without `layout` (stored by an older build): the tree is the grid that build showed, a vertical node of horizontal rows (`SplitTree.grid`). The old `sizes` become its shares when they are readable and were made for this many members. Otherwise the grid is even, and that is logged.

## 5. The view

`SplitPane` recurses over the tree (`SplitNode`): a leaf is a `SplitCell`, a node a row or column in a `GeometryReader`, each child framed by its share of the space left after the 6 pt gaps. Every gap is a `ResizeHandle`. Children are keyed by their first pane, so a resize rebuilds no terminal view. The tear-off and host behaviour of the cells is unchanged.

## 6. Removed

`SplitSizes`, `SplitLayout.rows`, `rowRanges` and `insertionIndex`, `ProjectSplit.sizes` and `gridSizes`. The old grid's row rule lives on only in `SplitTree.grid`, for migration and for `ProjectSplit(members:)`.
