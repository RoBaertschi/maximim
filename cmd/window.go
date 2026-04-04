package main

import (
	"context"

	"cgit.robaertschi.me/maximim/proto"
	"hazelnut.eclair.cafe/wlcl"
)

type Window struct {
	proto.RiverWindowV1
	proto.RiverNodeV1
	*DLLNode[Window]

	Parent *WindowStack
	Size   Vec2
}

func NewWindow(id proto.RiverWindowV1, parent *WindowStack) *Window {
	window := &Window{
		RiverWindowV1: id,
		RiverNodeV1:   id.GetNode(),
		DLLNode:       &DLLNode[Window]{},
		Parent:        parent,
	}

	window.RiverWindowV1.SetUserData(window)

	return window
}

func (w *Window) QueueUpdateSize(wm *WindowManager) {
	wm.ManagementQueue = append(wm.ManagementQueue, func(ctx context.Context, wm *WindowManager) {
		w.ProposeDimensions(w.Size.X, w.Size.Y)
		w.SetDimensionBounds(w.Size.X, w.Size.Y)
	})
}

// HandleRiverWindowV1AppId implements [proto.RiverWindowV1Data].
func (w *Window) HandleRiverWindowV1AppId(ctx context.Context, appId wlcl.NullString) {
}

// HandleRiverWindowV1Closed implements [proto.RiverWindowV1Data].
func (w *Window) HandleRiverWindowV1Closed(ctx context.Context) {
	w.Parent.RemoveWindow(ctx, w)
}

// HandleRiverWindowV1DecorationHint implements [proto.RiverWindowV1Data].
func (w *Window) HandleRiverWindowV1DecorationHint(ctx context.Context, hint uint32) {}

// HandleRiverWindowV1Dimensions implements [proto.RiverWindowV1Data].
func (w *Window) HandleRiverWindowV1Dimensions(ctx context.Context, width int32, height int32) {
	w.Size = Vec2{width, height}
}

// HandleRiverWindowV1DimensionsHint implements [proto.RiverWindowV1Data].
func (w *Window) HandleRiverWindowV1DimensionsHint(ctx context.Context, minWidth int32, minHeight int32, maxWidth int32, maxHeight int32) {
}

// HandleRiverWindowV1ExitFullscreenRequested implements [proto.RiverWindowV1Data].
func (w *Window) HandleRiverWindowV1ExitFullscreenRequested(ctx context.Context) {}

// HandleRiverWindowV1FullscreenRequested implements [proto.RiverWindowV1Data].
func (w *Window) HandleRiverWindowV1FullscreenRequested(ctx context.Context, output proto.RiverOutputV1) {
}

// HandleRiverWindowV1Identifier implements [proto.RiverWindowV1Data].
func (w *Window) HandleRiverWindowV1Identifier(ctx context.Context, identifier string) {}

// HandleRiverWindowV1MaximizeRequested implements [proto.RiverWindowV1Data].
func (w *Window) HandleRiverWindowV1MaximizeRequested(ctx context.Context) {}

// HandleRiverWindowV1MinimizeRequested implements [proto.RiverWindowV1Data].
func (w *Window) HandleRiverWindowV1MinimizeRequested(ctx context.Context) {}

// HandleRiverWindowV1Parent implements [proto.RiverWindowV1Data].
func (w *Window) HandleRiverWindowV1Parent(ctx context.Context, parent proto.RiverWindowV1) {}

// HandleRiverWindowV1PointerMoveRequested implements [proto.RiverWindowV1Data].
func (w *Window) HandleRiverWindowV1PointerMoveRequested(ctx context.Context, seat proto.RiverSeatV1) {
}

// HandleRiverWindowV1PointerResizeRequested implements [proto.RiverWindowV1Data].
func (w *Window) HandleRiverWindowV1PointerResizeRequested(ctx context.Context, seat proto.RiverSeatV1, edges uint32) {
}

// HandleRiverWindowV1PresentationHint implements [proto.RiverWindowV1Data].
func (w *Window) HandleRiverWindowV1PresentationHint(ctx context.Context, hint uint32) {}

// HandleRiverWindowV1ShowWindowMenuRequested implements [proto.RiverWindowV1Data].
func (w *Window) HandleRiverWindowV1ShowWindowMenuRequested(ctx context.Context, x int32, y int32) {
}

// HandleRiverWindowV1Title implements [proto.RiverWindowV1Data].
func (w *Window) HandleRiverWindowV1Title(ctx context.Context, title wlcl.NullString) {
}

// HandleRiverWindowV1UnmaximizeRequested implements [proto.RiverWindowV1Data].
func (w *Window) HandleRiverWindowV1UnmaximizeRequested(ctx context.Context) {
}

// HandleRiverWindowV1UnreliablePid implements [proto.RiverWindowV1Data].
func (w *Window) HandleRiverWindowV1UnreliablePid(ctx context.Context, unreliablePid int32) {
}
