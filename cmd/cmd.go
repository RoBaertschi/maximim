package main

import (
	"context"
	"fmt"
	"iter"
	"log/slog"
	"os"
	"time"

	"cgit.robaertschi.me/maximim/proto"
	"hazelnut.eclair.cafe/wlcl"
)

type ContextKey string

const (
	WindowManagerContextKey ContextKey = "wm"
	WorkspaceContextKey     ContextKey = "workspace"
	KeybindingsContextKey   ContextKey = "keybindings"
)

type DLLNodeInterface[E any] interface {
	Next() *E
	Prev() *E
	SetNext(*E)
	SetPrev(*E)
}

type DLLNode[E DLLNodeInterface[E]] struct {
	prev, next *E
}

func (n *DLLNode[E]) Next() *E {
	return n.next
}

func (n *DLLNode[E]) Prev() *E {
	return n.prev
}

func (n *DLLNode[E]) SetNext(v *E) {
	n.next = v
}

func (n *DLLNode[E]) SetPrev(v *E) {
	n.prev = v
}

type DLList[E DLLNodeInterface[E]] struct {
	First, Last *E
	Len         int
}

func (l *DLList[E]) All() iter.Seq[*E] {
	return func(yield func(*E) bool) {
		// visited := make(map[*E]struct{})
		for e := l.First; e != nil; e = (*e).Next() {
			if !yield(e) {
				return
			}

			// DLLList loop detection, in case of infinite loops or stuff
			// if _, ok := visited[e]; ok {
			// 	panic(fmt.Sprintf("loop in dll list %#v next=%v prev=%v", e, (*e).Next(), (*e).Prev()))
			// }
			// visited[e] = struct{}{}
		}
	}
}

func (l *DLList[E]) Backward() iter.Seq[*E] {
	return func(yield func(*E) bool) {
		for e := l.Last; e != nil; e = (*e).Prev() {
			if !yield(e) {
				return
			}
		}
	}
}

func (l *DLList[E]) AllFrom(from *E) iter.Seq[*E] {
	return func(yield func(*E) bool) {
		for e := from; e != nil; e = (*e).Next() {
			if !yield(e) {
				return
			}
		}
	}
}

func (l *DLList[E]) BackwardFrom(from *E) iter.Seq[*E] {
	return func(yield func(*E) bool) {
		for e := from; e != nil; e = (*e).Prev() {
			if !yield(e) {
				return
			}
		}
	}
}

func (l *DLList[E]) Prepend(value *E) {
	(*value).SetNext(l.First)
	(*value).SetPrev(nil)
	if l.First != nil {
		(*l.First).SetPrev(value)
	}
	if l.Last == nil {
		l.Last = value
	}
	l.First = value
	l.Len += 1
}

func (l *DLList[E]) Append(value *E) {
	(*value).SetNext(nil)
	(*value).SetPrev(l.Last)
	if l.Last != nil {
		(*l.Last).SetNext(value)
	}
	if l.First == nil {
		l.First = value
	}
	l.Last = value
	l.Len += 1
}

func (l *DLList[E]) InsertAfter(after, value *E) {
	if after == l.Last {
		l.Append(value)
	} else {
		next := (*after).Next()
		(*value).SetNext(next)
		if next != nil {
			(*next).SetPrev(value)
		}
		(*value).SetPrev(after)
		(*after).SetNext(value)
		l.Len += 1
	}
}

func (l *DLList[E]) InsertBefore(before, value *E) {
	if before == l.First {
		l.Prepend(value)
	} else {
		(*value).SetNext(before)
		prev := (*before).Prev()
		(*value).SetPrev(prev)
		if prev != nil {
			(*prev).SetNext(value)
		}
		(*before).SetPrev(value)
		l.Len += 1
	}
}

func (l *DLList[E]) Remove(value *E) {
	if value == nil {
		return
	}

	if l.First == value {
		l.First = (*value).Next()
	}

	if l.Last == value {
		l.Last = (*value).Prev()
	}

	if prev := (*value).Prev(); prev != nil {
		(*prev).SetNext((*value).Next())
	}

	if next := (*value).Next(); next != nil {
		(*next).SetPrev((*value).Prev())
	}

	(*value).SetNext(nil)
	(*value).SetPrev(nil)

	l.Len -= 1

	// Check for invalid list start and ends, just in case if it is ever needed
	// if l.Len == 0 {
	// 	if l.First != nil || l.Last != nil {
	// 		panic("broken dlllist remove or construction of list")
	// 	}
	//
	// } else {
	// 	if (*l.First).Prev() != nil || (*l.Last).Next() != nil {
	// 		panic("broken end and start of list")
	// 	}
	// }
}

type Vec2 struct {
	X, Y int32
}

type WindowStack struct {
	*DLLNode[WindowStack]
	Windows DLList[Window]
	Size    Vec2
}

func (w *WindowStack) GetFirst() *Window {
	if w == nil {
		return nil
	}
	return w.Windows.First
}

func (w *WindowStack) RemoveWindow(ctx context.Context, removedWindow *Window) {
	wm := ctx.Value(WindowManagerContextKey).(*WindowManager)
	workspace := ctx.Value(WorkspaceContextKey).(*Workspace)
	if wm.FocusedWindow == removedWindow {
		if newFocusedWindow := w.DLLNode.Prev().GetFirst(); newFocusedWindow != nil {
			wm.SetFocused(newFocusedWindow)
		} else {
			wm.SetFocused(w.DLLNode.Next().GetFirst())
		}
	}

	w.Windows.Remove(removedWindow)

	if w.Windows.Len <= 0 {
		workspace.Stacks.Remove(w)
		wm.ManagementQueue = append(wm.ManagementQueue, func(ctx context.Context, wm *WindowManager) {
			for seat := range wm.Seats.All() {
				if wm.FocusedWindow != nil {
					seat.FocusWindow(wm.FocusedWindow.RiverWindowV1)
				} else {
					seat.ClearFocus()
				}
			}
		})
		return
	}

	sizeToDistribute := removedWindow.Size.Y / int32(w.Windows.Len)
	sizeToDistributeMissing := removedWindow.Size.Y % int32(w.Windows.Len)

	for window := range w.Windows.All() {
		window.Size.Y += sizeToDistribute
	}

	if sizeToDistributeMissing > 0 {
		last := w.Windows.Last
		if last != nil {
			last.Size.Y += sizeToDistributeMissing
		}
	}
}

type WindowStackInsertAt int

const (
	WindowStackInsertAtTop WindowStackInsertAt = iota
	WindowStackInsertAtBottom
)

func (w *WindowStack) InsertWindow(ctx context.Context, newWindow *Window, insertAt WindowStackInsertAt) {
	workspace := ctx.Value(WorkspaceContextKey).(*Workspace)
	wm := ctx.Value(WindowManagerContextKey).(*WindowManager)

	slog.Info("insert window", "window", newWindow)

	if w.Windows.Len > 0 {
		scaleFactor := 1 / float32(w.Windows.Len+1)
		newSize := int32(float32(workspace.Output.Size.Y)*scaleFactor) / int32(w.Windows.Len)

		for window := range w.Windows.All() {
			window.Size.Y -= newSize
			window.QueueUpdateSize(wm)
		}

		wm.SetFocused(newWindow)
		switch insertAt {
		case WindowStackInsertAtBottom:
			w.Windows.Append(newWindow)
		case WindowStackInsertAtTop:
			w.Windows.Prepend(newWindow)
		default:
			panic(fmt.Sprintf("unexpected main.WindowStackInsertAt: %#v", insertAt))
		}
		newWindow.Size.Y = newSize
		newWindow.Size.X = w.Size.X
	} else {
		wm.SetFocused(newWindow)
		switch insertAt {
		case WindowStackInsertAtBottom:
			w.Windows.Append(newWindow)
		case WindowStackInsertAtTop:
			w.Windows.Prepend(newWindow)
		default:
			panic(fmt.Sprintf("unexpected main.WindowStackInsertAt: %#v", insertAt))
		}
		newWindow.Size.Y = workspace.Output.Size.Y
		newWindow.Size.X = workspace.Output.Size.X / 2
	}

	newWindow.QueueUpdateSize(wm)
}

type Workspace struct {
	Stacks DLList[WindowStack]
	Output *Output
}

type Output struct {
	proto.RiverOutputV1
	*DLLNode[Output]

	Size Vec2
}

func NewOutput(id proto.RiverOutputV1) *Output {
	output := &Output{
		RiverOutputV1: id,
		DLLNode:       &DLLNode[Output]{},
	}

	output.SetUserData(output)

	return output
}

// HandleRiverOutputV1Dimensions implements [proto.RiverOutputV1Data].
func (o *Output) HandleRiverOutputV1Dimensions(ctx context.Context, width int32, height int32) {
	o.Size.X = width
	o.Size.Y = height
}

// HandleRiverOutputV1Position implements [proto.RiverOutputV1Data].
func (o *Output) HandleRiverOutputV1Position(ctx context.Context, x int32, y int32) {
}

// HandleRiverOutputV1Removed implements [proto.RiverOutputV1Data].
func (o *Output) HandleRiverOutputV1Removed(ctx context.Context) {
}

// HandleRiverOutputV1WlOutput implements [proto.RiverOutputV1Data].
func (o *Output) HandleRiverOutputV1WlOutput(ctx context.Context, name uint32) {
}

type Seat struct {
	proto.RiverSeatV1
	*DLLNode[Seat]
}

func NewSeat(id proto.RiverSeatV1) *Seat {
	seat := &Seat{
		id,
		&DLLNode[Seat]{},
	}
	seat.SetUserData(seat)
	return seat
}

// HandleRiverSeatV1OpDelta implements [proto.RiverSeatV1Data].
func (s *Seat) HandleRiverSeatV1OpDelta(ctx context.Context, dx int32, dy int32) {
}

// HandleRiverSeatV1OpRelease implements [proto.RiverSeatV1Data].
func (s *Seat) HandleRiverSeatV1OpRelease(ctx context.Context) {
}

// HandleRiverSeatV1PointerEnter implements [proto.RiverSeatV1Data].
func (s *Seat) HandleRiverSeatV1PointerEnter(ctx context.Context, window proto.RiverWindowV1) {
}

// HandleRiverSeatV1PointerLeave implements [proto.RiverSeatV1Data].
func (s *Seat) HandleRiverSeatV1PointerLeave(ctx context.Context) {
}

// HandleRiverSeatV1PointerPosition implements [proto.RiverSeatV1Data].
func (s *Seat) HandleRiverSeatV1PointerPosition(ctx context.Context, x int32, y int32) {
}

// HandleRiverSeatV1Removed implements [proto.RiverSeatV1Data].
func (s *Seat) HandleRiverSeatV1Removed(ctx context.Context) {
	keybindings := ctx.Value(KeybindingsContextKey).(*Keybindings)
	keybindings.UninstallOnSeat(ctx, s)

	wm := ctx.Value(WindowManagerContextKey).(*WindowManager)
	wm.Seats.Remove(s)
}

// HandleRiverSeatV1ShellSurfaceInteraction implements [proto.RiverSeatV1Data].
func (s *Seat) HandleRiverSeatV1ShellSurfaceInteraction(ctx context.Context, shellSurface proto.RiverShellSurfaceV1) {
}

// HandleRiverSeatV1WindowInteraction implements [proto.RiverSeatV1Data].
func (s *Seat) HandleRiverSeatV1WindowInteraction(ctx context.Context, window proto.RiverWindowV1) {
}

// HandleRiverSeatV1WlSeat implements [proto.RiverSeatV1Data].
func (s *Seat) HandleRiverSeatV1WlSeat(ctx context.Context, name uint32) {
}

type WindowManager struct {
	WindowManager   proto.RiverWindowManagerV1
	XkbBindings     proto.RiverXkbBindingsV1
	Registry        proto.WlRegistry
	Workspace       Workspace
	Outputs         DLList[Output]
	Seats           DLList[Seat]
	FocusedWindow   *Window
	ManagementQueue []func(ctx context.Context, wm *WindowManager)
}

func (w *WindowManager) SetFocused(window *Window) {
	w.FocusedWindow = window
	w.ManagementQueue = append(w.ManagementQueue, func(ctx context.Context, wm *WindowManager) {
		if window == nil {
			for seat := range w.Seats.All() {
				seat.ClearFocus()
			}
		} else {
			for seat := range w.Seats.All() {
				seat.FocusWindow(window.RiverWindowV1)
			}
		}
	})
}

// HandleRiverWindowManagerV1Finished implements [proto.RiverWindowManagerV1Data].
func (w *WindowManager) HandleRiverWindowManagerV1Finished(ctx context.Context) {}

// HandleRiverWindowManagerV1ManageStart implements [proto.RiverWindowManagerV1Data].
func (w *WindowManager) HandleRiverWindowManagerV1ManageStart(ctx context.Context) {
	for _, op := range w.ManagementQueue {
		op(ctx, w)
	}
	w.ManagementQueue = nil
	w.WindowManager.ManageFinish()
}

// HandleRiverWindowManagerV1Output implements [proto.RiverWindowManagerV1Data].
func (w *WindowManager) HandleRiverWindowManagerV1Output(ctx context.Context, id proto.RiverOutputV1) {
	output := NewOutput(id)
	w.Outputs.Append(output)
	if w.Workspace.Output == nil {
		w.Workspace.Output = output
	}
}

// HandleRiverWindowManagerV1RenderStart implements [proto.RiverWindowManagerV1Data].
func (w *WindowManager) HandleRiverWindowManagerV1RenderStart(ctx context.Context) {
	x := int32(0)

	from := w.Workspace.Stacks.First
	if w.FocusedWindow != nil {
		from = w.FocusedWindow.Parent
		slog.Info("stack", "from", from)
	}

	for stack := range w.Workspace.Stacks.All() {
		if from != nil && stack != from {
			for window := range stack.Windows.All() {
				window.Hide()
			}
			continue
		}
		from = nil

		y := int32(0)
		maxX := int32(0)
		for window := range stack.Windows.All() {
			window.Show()
			window.SetPosition(x, y)
			slog.InfoContext(ctx, "rendered window", "x", x, "y", y)
			y += window.Size.Y
			maxX = max(maxX, window.Size.X)
		}
		stack.Size.X = maxX
		x += maxX
	}

	w.WindowManager.RenderFinish()
}

// HandleRiverWindowManagerV1Seat implements [proto.RiverWindowManagerV1Data].
func (w *WindowManager) HandleRiverWindowManagerV1Seat(ctx context.Context, id proto.RiverSeatV1) {
	seat := NewSeat(id)
	w.Seats.Append(seat)

	keybindings := ctx.Value(KeybindingsContextKey).(*Keybindings)
	keybindings.InstallOnSeat(ctx, seat)
	slog.Info("found seat", "seat", id)
}

// HandleRiverWindowManagerV1SessionLocked implements [proto.RiverWindowManagerV1Data].
func (w *WindowManager) HandleRiverWindowManagerV1SessionLocked(ctx context.Context) {}

// HandleRiverWindowManagerV1SessionUnlocked implements [proto.RiverWindowManagerV1Data].
func (w *WindowManager) HandleRiverWindowManagerV1SessionUnlocked(ctx context.Context) {}

// HandleRiverWindowManagerV1Unavailable implements [proto.RiverWindowManagerV1Data].
func (w *WindowManager) HandleRiverWindowManagerV1Unavailable(ctx context.Context) {
	slog.ErrorContext(ctx, "window manager is unavailable")
	os.Exit(1)
}

// HandleRiverWindowManagerV1Window implements [proto.RiverWindowManagerV1Data].
func (w *WindowManager) HandleRiverWindowManagerV1Window(ctx context.Context, id proto.RiverWindowV1) {
	stack := new(WindowStack{DLLNode: &DLLNode[WindowStack]{}})

	if w.FocusedWindow != nil {
		w.Workspace.Stacks.InsertAfter(w.FocusedWindow.Parent, stack)
	} else {
		w.Workspace.Stacks.Append(stack)
	}

	window := NewWindow(id, stack)
	stack.InsertWindow(ctx, window, WindowStackInsertAtTop)
}

// HandleWlRegistryGlobal implements [proto.WlRegistryData].
func (w *WindowManager) HandleWlRegistryGlobal(ctx context.Context, name uint32, interface_ string, version uint32) {
	switch interface_ {
	case proto.RiverWindowManagerV1Name:
		if version < 4 {
			slog.ErrorContext(ctx, "unsupported river_window_manager_v1 version", "version", version, "expected_version", 4)
			os.Exit(1)
		}
		w.WindowManager = proto.As[proto.RiverWindowManagerV1](w.Registry.Bind(name, interface_, 4))
		w.WindowManager.SetUserData(w)
	case proto.RiverXkbBindingsV1Name:
		w.XkbBindings = proto.As[proto.RiverXkbBindingsV1](w.Registry.Bind(name, interface_, 1))
		w.XkbBindings.SetUserData(w)
	}
}

// HandleWlRegistryGlobalRemove implements [proto.WlRegistryData].
func (w *WindowManager) HandleWlRegistryGlobalRemove(ctx context.Context, name uint32) {}

func main() {
	ctx := context.Background()
	deadline, cancelDeadline := context.WithDeadline(ctx, time.Now().Add(time.Second*2))
	defer cancelDeadline()

	os.Setenv("WAYLAND_DISPLAY", "wayland-2")
	connection, err := wlcl.Connect(deadline, "")
	if err != nil {
		slog.ErrorContext(deadline, "could not connect to wayland", "err", err)
		return
	}

	display := proto.As[proto.WlDisplay](connection.Init(proto.Interfaces))

	os.Unsetenv("WAYLAND_DEBUG")

	wm := new(WindowManager)

	wm.Registry = display.GetRegistry()
	wm.Registry.SetUserData(wm)

	err = wlcl.Roundtrip(ctx, display)
	if err != nil {
		slog.ErrorContext(ctx, "could not connect to wayland display", "err", err)
		return
	}

	if !wm.WindowManager.IsSet() || !wm.XkbBindings.IsSet() {
		slog.ErrorContext(ctx, "missing required globals",
			"WindowManager", wm.WindowManager,
			"XkbBindings", wm.XkbBindings,
		)
	}

	ctx = context.WithValue(ctx, WindowManagerContextKey, wm)
	ctx = context.WithValue(ctx, WorkspaceContextKey, &wm.Workspace) // TODO(robin): support multiple workspaces
	ctx = context.WithValue(ctx, KeybindingsContextKey, NewKeybindings())

	err = connection.Dispatch(ctx)
	for err == nil {
		err = connection.Dispatch(ctx)
	}

	// if err != nil {
	slog.ErrorContext(ctx, "could not dispatch connection", "err", err)
	os.Exit(1)
	// }
}
