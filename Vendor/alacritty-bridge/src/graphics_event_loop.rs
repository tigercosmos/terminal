//! Alacritty's PTY event loop with Kitty graphics interception at the parser
//! boundary, so image commands observe the exact live cursor and scroll state.
//!
//! The structure follows `alacritty_terminal::event_loop` and Termy's native
//! runtime loop. Termy's MIT license is in `../TERMY_LICENSE`.

use crate::{
    kitty_graphics::{
        KittyGraphicsInterceptor, KittyGraphicsItem, KittyGraphicsScreen, KittyGraphicsSize,
        KittyGraphicsStore,
    },
    kitty_graphics_tracking::{advance_cursor, advance_text, KittyGraphicsCursorTracker},
};
use alacritty_terminal::{
    event::{Event, EventListener, Notify, OnResize, WindowSize},
    grid::Dimensions,
    sync::FairMutex,
    term::{Term, TermMode},
    tty,
    vte::ansi,
};
use polling::{Event as PollingEvent, Events, PollMode, Poller};
use std::{
    borrow::Cow,
    collections::VecDeque,
    io::{self, ErrorKind, Read, Write},
    num::NonZeroUsize,
    sync::{
        mpsc::{self, Receiver, Sender, TryRecvError},
        Arc,
    },
    thread::JoinHandle,
    time::Instant,
};

const READ_BUFFER_SIZE: usize = 0x10_0000;
const MAX_LOCKED_READ: usize = u16::MAX as usize;
const PTY_READ_WRITE_TOKEN: usize = 0;
const PTY_CHILD_EVENT_TOKEN: usize = 1;
/// `EIO`, which is 5 on every Linux architecture. Spelled out rather than
/// adding `libc` as a direct dependency, and a `Cargo.lock` change, for one
/// constant.
#[cfg(target_os = "linux")]
const LINUX_EIO: i32 = 5;

/// Lets a test steer and observe the next event loop built on its thread.
/// `terminal_alacritty_new` builds the loop on the caller's thread, so tests
/// running in parallel never pick up each other's probe.
#[cfg(test)]
#[derive(Default)]
pub(crate) struct EventLoopProbe {
    /// Never act on the master's readiness, as though the child's exit always
    /// won the race, so output reaches the grid only if the exit path reads it.
    pub(crate) ignore_pty_readiness: bool,
    /// Fail every change to the master's registration, as the kernel can.
    pub(crate) fail_reregister: bool,
    /// How many times the poller has woken the loop.
    pub(crate) wakeups: std::sync::atomic::AtomicUsize,
}

#[cfg(test)]
thread_local! {
    pub(crate) static NEXT_EVENT_LOOP_PROBE: std::cell::RefCell<Option<Arc<EventLoopProbe>>> =
        const { std::cell::RefCell::new(None) };
}

#[derive(Debug)]
pub(crate) enum GraphicsMsg {
    Input(Cow<'static, [u8]>),
    Shutdown,
    Resize(WindowSize),
}

pub(crate) struct GraphicsEventLoop<T: tty::EventedPty, U: EventListener> {
    poller: Arc<Poller>,
    pty: T,
    receiver: PeekableReceiver<GraphicsMsg>,
    sender: Sender<GraphicsMsg>,
    terminal: Arc<FairMutex<Term<U>>>,
    event_proxy: U,
    graphics: Arc<FairMutex<KittyGraphicsStore>>,
    graphics_size: Arc<FairMutex<KittyGraphicsSize>>,
    #[cfg(test)]
    probe: Option<Arc<EventLoopProbe>>,
}

impl<T, U> GraphicsEventLoop<T, U>
where
    T: tty::EventedPty + OnResize + Send + 'static,
    U: EventListener + Send + 'static,
{
    pub(crate) fn new(
        terminal: Arc<FairMutex<Term<U>>>,
        event_proxy: U,
        pty: T,
        graphics: Arc<FairMutex<KittyGraphicsStore>>,
        graphics_size: Arc<FairMutex<KittyGraphicsSize>>,
    ) -> io::Result<Self> {
        let (sender, receiver) = mpsc::channel();
        let poller = Arc::new(Poller::new()?);
        Ok(Self {
            poller,
            pty,
            receiver: PeekableReceiver::new(receiver),
            sender,
            terminal,
            event_proxy,
            graphics,
            graphics_size,
            #[cfg(test)]
            probe: NEXT_EVENT_LOOP_PROBE.with(|probe| probe.borrow_mut().take()),
        })
    }

    pub(crate) fn channel(&self) -> GraphicsEventLoopSender {
        GraphicsEventLoopSender {
            sender: self.sender.clone(),
            poller: self.poller.clone(),
        }
    }

    fn drain_messages(&mut self, state: &mut GraphicsEventLoopState) -> bool {
        while let Some(message) = self.receiver.recv() {
            match message {
                GraphicsMsg::Input(input) => state.write_list.push_back(input),
                GraphicsMsg::Resize(size) => {
                    state.graphics_cursor_tracker.reset_scroll_region();
                    self.pty.on_resize(size);
                }
                GraphicsMsg::Shutdown => return false,
            }
        }
        true
    }

    fn parse_output(
        &self,
        state: &mut GraphicsEventLoopState,
        terminal: &mut Term<U>,
        bytes: &[u8],
    ) -> bool {
        let mut graphics_changed = false;
        for item in state.graphics_interceptor.process(bytes) {
            match item {
                KittyGraphicsItem::Text(text) => {
                    let track_scrolls = self.graphics.lock().state.has_placements();
                    let effects = advance_text(
                        &mut state.graphics_cursor_tracker,
                        &mut state.parser,
                        terminal,
                        &text,
                        track_scrolls,
                    );
                    let mut graphics = self.graphics.lock();
                    if effects.apply_to(&mut graphics.state) {
                        graphics.mark_changed();
                        graphics_changed = true;
                    }
                }
                KittyGraphicsItem::Command(command) => {
                    // Alacritty buffers everything between DECSET/DECRST 2026,
                    // including cursor movement. Kitty commands are intercepted
                    // outside that parser, so commit the buffered terminal
                    // operations before reading the cursor used to anchor an
                    // image placement. Terminal still suppresses presentation until
                    // the outer synchronized update ends, preserving atomicity.
                    if state.parser.sync_bytes_count() > 0 {
                        state.parser.stop_sync(terminal);
                    }
                    let cursor = terminal.grid().cursor.point;
                    let screen = KittyGraphicsScreen::from_alternate_screen(
                        terminal.mode().contains(TermMode::ALT_SCREEN),
                    );
                    let full_screen_scroll_region = state
                        .graphics_cursor_tracker
                        .region_covers_full_screen(terminal.grid().screen_lines());
                    let mut size = *self.graphics_size.lock();
                    size.columns = terminal.grid().columns();
                    size.rows = terminal.grid().screen_lines();
                    let result = {
                        let mut graphics = self.graphics.lock();
                        let result = graphics.state.apply(
                            command,
                            cursor.column.0,
                            cursor.line.0.max(0) as usize,
                            terminal.grid().history_size(),
                            size,
                            screen,
                        );
                        if result.changed {
                            graphics.mark_changed();
                        }
                        result
                    };
                    if let Some(response) = result.response {
                        state.write_list.push_back(Cow::Owned(response));
                    }
                    graphics_changed |= result.changed;
                    if result.cursor_advance_screen == Some(screen) {
                        if let Some((columns, rows)) = result.cursor_advance {
                            let untracked_scroll =
                                advance_cursor(terminal, columns, rows, full_screen_scroll_region);
                            if untracked_scroll > 0 {
                                let mut graphics = self.graphics.lock();
                                if graphics
                                    .state
                                    .scroll_up_without_history(untracked_scroll, screen)
                                {
                                    graphics.mark_changed();
                                    graphics_changed = true;
                                }
                            }
                        }
                    }
                }
            }
        }
        graphics_changed
    }

    /// Reads and parses what the master holds, up to `MAX_LOCKED_READ` bytes
    /// at a time, and returns how many bytes it took. A read that fails after
    /// others succeeded still has what they took parsed and announced before
    /// the error is returned: on Linux that failure is usually the slave
    /// hanging up just after its last output, and nothing else would draw it.
    fn pty_read(
        &mut self,
        state: &mut GraphicsEventLoopState,
        buffer: &mut [u8],
    ) -> io::Result<usize> {
        let mut unprocessed = 0;
        let mut processed = 0;
        let mut graphics_changed = false;
        let _terminal_lease = self.terminal.lease();
        let mut terminal = None;
        let mut failure = None;

        loop {
            match self.pty.reader().read(&mut buffer[unprocessed..]) {
                Ok(0) if unprocessed == 0 => break,
                Ok(count) => unprocessed += count,
                Err(error) => match error.kind() {
                    ErrorKind::Interrupted | ErrorKind::WouldBlock => {
                        if unprocessed == 0 {
                            break;
                        }
                    }
                    _ => {
                        failure = Some(error);
                        if unprocessed == 0 {
                            break;
                        }
                    }
                },
            }

            // No further read will come round to parse what is buffered once
            // a read has failed, so wait for the terminal rather than retry.
            let terminal = match &mut terminal {
                Some(terminal) => terminal,
                None => terminal.insert(match self.terminal.try_lock_unfair() {
                    None if unprocessed >= READ_BUFFER_SIZE || failure.is_some() => {
                        self.terminal.lock_unfair()
                    }
                    None => continue,
                    Some(terminal) => terminal,
                }),
            };

            graphics_changed |= self.parse_output(state, &mut **terminal, &buffer[..unprocessed]);
            processed += unprocessed;
            unprocessed = 0;

            if processed >= MAX_LOCKED_READ || failure.is_some() {
                break;
            }
        }

        if graphics_changed || (state.parser.sync_bytes_count() < processed && processed > 0) {
            self.event_proxy.send_event(Event::Wakeup);
        }
        match failure {
            Some(error) => Err(error),
            None => Ok(processed),
        }
    }

    /// Reads everything the master still holds, at the points after which no
    /// readiness will be reported for what is left: the child's exit, which
    /// ends the loop, and a hangup, after which the master is watched only for
    /// edges. Bounded because a process left holding the slave after the child
    /// exits could otherwise keep the loop here; the kernel buffers far less
    /// than the bound for a writer that has stopped. Fails with the error that
    /// stopped it, which is `EIO` for as long as nothing holds the slave.
    #[cfg(target_os = "linux")]
    fn pty_drain(
        &mut self,
        state: &mut GraphicsEventLoopState,
        buffer: &mut [u8],
    ) -> io::Result<()> {
        let mut drained = 0;
        while drained < READ_BUFFER_SIZE {
            match self.pty_read(state, buffer)? {
                0 => break,
                count => drained += count,
            }
        }
        Ok(())
    }

    /// Handles the master hanging up because every process closed the slave,
    /// which can happen well before the child exits, as with `exec sleep 600
    /// 0<&- 1>&- 2>&-`. epoll reports a hangup whatever the interest, so a
    /// level-triggered master would wake the loop without pause until the
    /// child-exit event; it moves to edge triggering instead, which still
    /// reports anything written after the slave is opened again, as through
    /// `/dev/tty`, and the master turning writable. Input is still written:
    /// the kernel keeps it for the slave, since an open master holds a count
    /// on it and so never fails a write for its hangup, and a program that
    /// opens the terminal again reads what was typed meanwhile.
    #[cfg(target_os = "linux")]
    fn pty_hang_up(
        &mut self,
        state: &mut GraphicsEventLoopState,
        buffer: &mut [u8],
        interest: PollingEvent,
    ) -> io::Result<()> {
        let _ = self.pty_drain(state, buffer);
        self.reregister(interest, PollMode::Edge)
    }

    /// Tells the host the terminal has ended when the loop stops on an error
    /// rather than the child's exit. The PTY goes with the loop, which hangs
    /// up the child, so a host left unaware would keep a pane open with
    /// nothing behind it.
    fn announce_exit(&self) {
        self.terminal.lock().exit();
        self.event_proxy.send_event(Event::Wakeup);
    }

    fn reregister(&mut self, interest: PollingEvent, mode: PollMode) -> io::Result<()> {
        #[cfg(test)]
        if self
            .probe
            .as_ref()
            .is_some_and(|probe| probe.fail_reregister)
        {
            return Err(io::Error::other("the test refused the registration"));
        }
        self.pty.reregister(&self.poller, interest, mode)
    }

    fn pty_write(&mut self, state: &mut GraphicsEventLoopState) -> io::Result<()> {
        state.ensure_next();
        'write_many: while let Some(mut current) = state.take_current() {
            'write_one: loop {
                match self.pty.writer().write(current.remaining_bytes()) {
                    Ok(0) => {
                        state.set_current(Some(current));
                        break 'write_many;
                    }
                    Ok(count) => {
                        current.advance(count);
                        if current.finished() {
                            state.goto_next();
                            break 'write_one;
                        }
                    }
                    Err(error) => {
                        state.set_current(Some(current));
                        match error.kind() {
                            ErrorKind::Interrupted | ErrorKind::WouldBlock => break 'write_many,
                            _ => return Err(error),
                        }
                    }
                }
            }
        }
        Ok(())
    }

    pub(crate) fn spawn(mut self) -> JoinHandle<()> {
        std::thread::Builder::new()
            .name("Terminal Alacritty PTY".into())
            .spawn(move || {
                let mut state = GraphicsEventLoopState::default();
                let mut buffer = [0u8; READ_BUFFER_SIZE];
                let poll_mode = PollMode::Level;
                let mut interest = PollingEvent::readable(0);

                if let Err(error) = unsafe { self.pty.register(&self.poller, interest, poll_mode) }
                {
                    eprintln!("terminal: Alacritty event loop registration failed: {error}");
                    self.announce_exit();
                    return;
                }

                #[cfg(target_os = "linux")]
                let mut hung_up = false;

                let mut events = Events::with_capacity(NonZeroUsize::new(1024).unwrap());
                // Whether the loop ended on an error, which the host has yet
                // to hear of; a shutdown or the child's exit needs no word.
                let failed = 'event_loop: loop {
                    let timeout = state
                        .parser
                        .sync_timeout()
                        .sync_timeout()
                        .map(|timeout| timeout.saturating_duration_since(Instant::now()));
                    events.clear();
                    if let Err(error) = self.poller.wait(&mut events, timeout) {
                        match error.kind() {
                            ErrorKind::Interrupted => continue,
                            _ => {
                                eprintln!("terminal: Alacritty polling failed: {error}");
                                break true;
                            }
                        }
                    }
                    #[cfg(test)]
                    if let Some(probe) = &self.probe {
                        probe
                            .wakeups
                            .fetch_add(1, std::sync::atomic::Ordering::Relaxed);
                    }

                    if events.is_empty() && self.receiver.peek().is_none() {
                        state.parser.stop_sync(&mut *self.terminal.lock());
                        self.event_proxy.send_event(Event::Wakeup);
                        continue;
                    }
                    if !self.drain_messages(&mut state) {
                        break false;
                    }

                    for event in events.iter() {
                        match event.key {
                            PTY_CHILD_EVENT_TOKEN => {
                                if let Some(tty::ChildEvent::Exited(status)) =
                                    self.pty.next_child_event()
                                {
                                    // The child's last output can still sit in the
                                    // master: epoll may list this token ahead of the
                                    // master's in the same batch, or report the exit
                                    // before the master turns readable at all. Nothing
                                    // reads the master after this, so `printf final;
                                    // exit` lost `final`.
                                    #[cfg(target_os = "linux")]
                                    let _ = self.pty_drain(&mut state, &mut buffer);
                                    if let Some(status) = status {
                                        self.event_proxy.send_event(Event::ChildExit(status));
                                    }
                                    self.terminal.lock().exit();
                                    self.event_proxy.send_event(Event::Wakeup);
                                    break 'event_loop false;
                                }
                            }
                            PTY_READ_WRITE_TOKEN => {
                                #[cfg(test)]
                                if self
                                    .probe
                                    .as_ref()
                                    .is_some_and(|probe| probe.ignore_pty_readiness)
                                {
                                    continue;
                                }
                                // An edge on a hung-up master is output from a
                                // process that opened the slave again, the master
                                // turning writable, or the one report epoll makes
                                // as the master is re-armed. A read that would
                                // block rather than fail with `EIO` means a process
                                // holds the slave again, and the master goes back
                                // to level triggering; so does a drain cut short by
                                // its bound, and if the slave is in fact still
                                // closed the master reports the hangup at once.
                                #[cfg(target_os = "linux")]
                                if hung_up {
                                    match self.pty_drain(&mut state, &mut buffer) {
                                        Err(error) if error.raw_os_error() == Some(LINUX_EIO) => {}
                                        Err(error) => {
                                            eprintln!("terminal: Alacritty PTY read failed: {error}");
                                            break 'event_loop true;
                                        }
                                        Ok(()) => {
                                            hung_up = false;
                                            if let Err(error) = self.reregister(interest, poll_mode) {
                                                eprintln!(
                                                    "terminal: Alacritty PTY registration update failed: {error}"
                                                );
                                                break 'event_loop true;
                                            }
                                        }
                                    }
                                    if event.writable {
                                        if let Err(error) = self.pty_write(&mut state) {
                                            eprintln!("terminal: Alacritty PTY write failed: {error}");
                                            break 'event_loop true;
                                        }
                                    }
                                    continue;
                                }
                                // epoll flags a hangup together with readable when the
                                // slave closes with output still buffered, as when a
                                // command prints and exits at once; skipping it lost
                                // that output on Linux. Read what is there first. The
                                // kqueue backend never reports a hangup, so macOS is
                                // unaffected either way. `polling` reports every epoll
                                // hangup as readable too, with output behind it or
                                // none, so on Linux this never passes one over: the
                                // read meets `EIO` and the hangup is recorded below.
                                if event.is_interrupt() && !event.readable {
                                    continue;
                                }
                                let read = if event.readable {
                                    self.pty_read(&mut state, &mut buffer).map(|_| ())
                                } else {
                                    Ok(())
                                };
                                // Linux fails a read on the PTY master with `EIO` once
                                // every process has closed the slave, which is how a
                                // shell's exit often arrives ahead of its SIGCHLD.
                                // Ending the loop here skipped the child event, so the
                                // host never heard the shell had gone. Wait for the
                                // child event instead, as
                                // `alacritty_terminal::event_loop` does.
                                #[cfg(target_os = "linux")]
                                let (read, hangs_up) = match read {
                                    Err(error) if error.raw_os_error() == Some(LINUX_EIO) => {
                                        (Ok(()), true)
                                    }
                                    read => (read, event.is_interrupt()),
                                };
                                if let Err(error) = read {
                                    eprintln!("terminal: Alacritty PTY read failed: {error}");
                                    break 'event_loop true;
                                }
                                #[cfg(target_os = "linux")]
                                if hangs_up {
                                    hung_up = true;
                                    if let Err(error) =
                                        self.pty_hang_up(&mut state, &mut buffer, interest)
                                    {
                                        eprintln!(
                                            "terminal: Alacritty PTY registration update failed: {error}"
                                        );
                                        break 'event_loop true;
                                    }
                                    continue;
                                }
                                if event.writable {
                                    if let Err(error) = self.pty_write(&mut state) {
                                        eprintln!("terminal: Alacritty PTY write failed: {error}");
                                        break 'event_loop true;
                                    }
                                }
                            }
                            _ => {}
                        }
                    }

                    let needs_write = state.needs_write();
                    if needs_write != interest.writable {
                        interest.writable = needs_write;
                        // A hung-up master stays edge triggered, as
                        // `pty_hang_up` explains.
                        #[cfg(target_os = "linux")]
                        let poll_mode = if hung_up { PollMode::Edge } else { poll_mode };
                        if let Err(error) = self.reregister(interest, poll_mode) {
                            eprintln!(
                                "terminal: Alacritty PTY registration update failed: {error}"
                            );
                            break true;
                        }
                    }
                };
                let _ = self.pty.deregister(&self.poller);
                if failed {
                    self.announce_exit();
                }
            })
            .expect("spawn Terminal Alacritty PTY event loop")
    }
}

struct Writing {
    source: Cow<'static, [u8]>,
    written: usize,
}

impl Writing {
    fn new(source: Cow<'static, [u8]>) -> Self {
        Self { source, written: 0 }
    }

    fn advance(&mut self, count: usize) {
        self.written += count;
    }

    fn remaining_bytes(&self) -> &[u8] {
        &self.source[self.written..]
    }

    fn finished(&self) -> bool {
        self.written >= self.source.len()
    }
}

#[derive(Clone)]
pub(crate) struct GraphicsEventLoopSender {
    sender: Sender<GraphicsMsg>,
    poller: Arc<Poller>,
}

impl GraphicsEventLoopSender {
    pub(crate) fn send(&self, message: GraphicsMsg) -> io::Result<()> {
        self.sender
            .send(message)
            .map_err(|error| io::Error::new(ErrorKind::BrokenPipe, error.to_string()))?;
        self.poller.notify()
    }
}

pub(crate) struct GraphicsNotifier(pub(crate) GraphicsEventLoopSender);

impl Notify for GraphicsNotifier {
    fn notify<B>(&self, bytes: B)
    where
        B: Into<Cow<'static, [u8]>>,
    {
        let bytes = bytes.into();
        if !bytes.is_empty() {
            let _ = self.0.send(GraphicsMsg::Input(bytes));
        }
    }
}

impl OnResize for GraphicsNotifier {
    fn on_resize(&mut self, size: WindowSize) {
        let _ = self.0.send(GraphicsMsg::Resize(size));
    }
}

#[derive(Default)]
struct GraphicsEventLoopState {
    write_list: VecDeque<Cow<'static, [u8]>>,
    writing: Option<Writing>,
    parser: ansi::Processor,
    graphics_interceptor: KittyGraphicsInterceptor,
    graphics_cursor_tracker: KittyGraphicsCursorTracker,
}

impl GraphicsEventLoopState {
    fn ensure_next(&mut self) {
        if self.writing.is_none() {
            self.goto_next();
        }
    }

    fn goto_next(&mut self) {
        self.writing = self.write_list.pop_front().map(Writing::new);
    }

    fn take_current(&mut self) -> Option<Writing> {
        self.writing.take()
    }

    fn set_current(&mut self, current: Option<Writing>) {
        self.writing = current;
    }

    fn needs_write(&self) -> bool {
        self.writing.is_some() || !self.write_list.is_empty()
    }
}

struct PeekableReceiver<T> {
    receiver: Receiver<T>,
    peeked: Option<T>,
}

impl<T> PeekableReceiver<T> {
    fn new(receiver: Receiver<T>) -> Self {
        Self {
            receiver,
            peeked: None,
        }
    }

    fn peek(&mut self) -> Option<&T> {
        if self.peeked.is_none() {
            self.peeked = self.receiver.try_recv().ok();
        }
        self.peeked.as_ref()
    }

    fn recv(&mut self) -> Option<T> {
        if self.peeked.is_some() {
            self.peeked.take()
        } else {
            match self.receiver.try_recv() {
                Err(TryRecvError::Disconnected) => None,
                result => result.ok(),
            }
        }
    }
}
