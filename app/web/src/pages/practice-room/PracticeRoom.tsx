import { useEffect, useId, useRef, useState, type Dispatch } from "react";
import { DSButton, DSPanel, Icon } from "../../components/ui";
import { canEdit, hostId, localMember, phases, stations, type Action, type Member, type Phase, type Preview, type Room, type Station } from "./preview";
import { roomLanguage, t } from "./text";
import "./practice-room.css";

type Send = Dispatch<Action>;
type RoomProps = { room: Room; send: Send };

function clock(seconds: number) {
  return Math.floor(seconds / 60) + ":" + String(seconds % 60).padStart(2, "0");
}

function stationName(seat: Station) {
  return (seat.startsWith("R") ? t.red : t.blue) + " " + seat[1];
}

export function PracticeRoom({ room, send }: { room: Preview; send: Send }) {
  const section = useRef<HTMLElement>(null);
  const previousStage = useRef(room.stage);
  useEffect(() => {
    if (room.stage === previousStage.current) return;
    previousStage.current = room.stage;
    section.current?.focus({ preventScroll: true });
    section.current?.closest("main")?.scrollTo(0, 0);
  }, [room.stage]);

  return (
    <section ref={section} tabIndex={-1} className="practice-room" lang={roomLanguage}
      aria-label={room.stage === "entry" ? t.page : { lobby: t.lobby, running: t.running, finished: t.finished }[room.stage]}
      onKeyDown={event => {
        // Return on a focused room button activates its local action. Keep it out of the shell's
        // window-level Return/Disable handler, just as native form inputs are kept out of it.
        if (event.key === "Enter" && event.target instanceof HTMLButtonElement) event.stopPropagation();
      }}>
      <div className="pr-preview-line">
        <span><Icon name="desktopcomputer" />{t.preview}</span>
        <span>{t.previewHint}</span>
      </div>
      {room.stage === "entry" ? <Entry code={room.code} send={send} /> : <>
        <RoomHeader room={room} send={send} />
        {room.stage === "lobby" ? <>
          <AllianceBoard room={room} send={send} />
          <div className="pr-grid">
            <Schedule room={room} send={send} />
            {room.localId === hostId && <Permissions room={room} send={send} />}
          </div>
        </> : <MatchView room={room} send={send} />}
      </>}
    </section>
  );
}

function Entry({ code, send }: { code: string; send: Send }) {
  const hint = useId();
  const field = useId();
  return (
    <div className="pr-grid pr-entry">
      <DSPanel title={t.create} subtitle={t.createHint}>
        <div className="pr-entry-action">
          <DSButton color="accent" prominent icon="flag" onClick={() => send({ type: "create" })}>{t.createAction}</DSButton>
        </div>
      </DSPanel>
      <DSPanel title={t.join} subtitle={t.joinHint}>
        <form onSubmit={event => { event.preventDefault(); send({ type: "join" }); }}>
          <label className="pr-field-label" htmlFor={field}>{t.code}</label>
          <div className="pr-actions">
            <input id={field} className="ds-input pr-code-input" type="text" inputMode="numeric" autoComplete="off"
              spellCheck={false} dir="ltr" placeholder="000000" value={code} aria-describedby={hint}
              onChange={event => send({ type: "code", value: event.target.value })} />
            <DSButton type="submit" disabled={code.length !== 6}>{t.join}</DSButton>
          </div>
          <small id={hint} aria-live="polite">{code.length > 0 && code.length < 6 ? t.joinDigits(6 - code.length) : ""}</small>
        </form>
      </DSPanel>
    </div>
  );
}

function RoomHeader({ room, send }: RoomProps) {
  const local = localMember(room);
  const host = room.localId === hostId;
  const pending = room.members.filter(member => !member.ready);
  return (
    <div className="pr-room-head">
      <div className="pr-room-identity">
        <div className="pr-code-block"><span>{t.code}</span><bdi className="pr-code">{room.code}</bdi></div>
        <div className="pr-local">
          <div className="pr-eyebrow">{t.localStation}</div>
          <strong>{local.id}{host && <small> · {t.host}</small>}</strong>
          <span className={'pr-seat-label ' + (local.station.startsWith("R") ? "pr-red" : "pr-blue")}>{stationName(local.station)}</span>
        </div>
        <DSButton className="pr-leave" onClick={() => send({ type: "leave" })}>{t.leave}</DSButton>
      </div>
      {room.stage === "lobby" && <div className="pr-check-in">
        <div className="pr-ready-total" role="status">
          <strong>{t.readyCount} <span className="pr-digits">{room.members.length - pending.length} / {room.members.length}</span></strong>
          <small>{pending.length ? t.notReady + " · " + pending.map(member => member.id).join(" · ") : t.allReady}</small>
        </div>
        <div className="pr-start-group">
          <div className="pr-actions">
            <DSButton color={local.ready ? undefined : "accent"} prominent={!local.ready}
              aria-pressed={local.ready} onClick={() => send({ type: "ready" })}>
              {local.ready ? t.unready : t.readyUp}
            </DSButton>
            {host
              ? <DSButton color="accent" prominent={local.ready} disabled={!local.ready} icon="flag"
                  onClick={() => send({ type: "start" })}>{t.start}</DSButton>
              : local.ready && <DSButton onClick={() => send({ type: "simulateStart" })}>{t.simulate}</DSButton>}
          </div>
          {host && !local.ready && <small>{t.startHint}</small>}
          {!host && local.ready && <small role="status">{t.waiting}</small>}
        </div>
      </div>}
    </div>
  );
}

function MemberName({ member, localId }: { member: Member; localId: string }) {
  return (
    <span className="pr-member-name">
      <strong>{member.id}</strong>
      {member.id === localId && <span className="pr-you">{t.local}</span>}
      {member.id === hostId && <small>{t.host}</small>}
    </span>
  );
}

function AllianceBoard({ room, send }: RoomProps) {
  const canAssign = room.localId === hostId;
  function assign(member: Member, station: Station) {
    send({ type: "assign", id: member.id, station });
    // The control moves to a different slot, possibly across the board. Keep keyboard focus with the DS.
    requestAnimationFrame(() => document.getElementById("pr-seat-" + station)?.focus());
  }
  return (
    <DSPanel title={t.roster}>
      <div className="pr-alliances">
        {(["R", "B"] as const).map(side => (
          <section key={side} className={"pr-alliance " + (side === "R" ? "pr-red" : "pr-blue")}>
            <h3>{side === "R" ? t.red : t.blue}<span>{room.members.filter(member => member.station.startsWith(side)).length} / 3</span></h3>
            <ol>
              {stations.filter(seat => seat.startsWith(side)).map(seat => {
                const member = room.members.find(candidate => candidate.station === seat);
                return <li key={seat} className={member ? "" : "pr-open"}>
                  {member && canAssign ? (
                    <select className="ds-select pr-seat-select" id={"pr-seat-" + member.station}
                      aria-label={member.id + " · " + t.station} value={seat}
                      onChange={event => assign(member, event.target.value as Station)}>
                      {stations.map(option => {
                        const owner = room.members.find(candidate => candidate.id !== member.id && candidate.station === option);
                        return <option key={option} value={option} disabled={!!owner}>
                          {stationName(option)}{owner ? " · " + owner.id : ""}
                        </option>;
                      })}
                    </select>
                  ) : <span className="pr-static-seat">{stationName(seat)}</span>}
                  {member ? <>
                    <MemberName member={member} localId={room.localId} />
                    <span className={'pr-ready-state' + (member.ready ? " is-ready" : "")}>
                      <Icon name={member.ready ? "checkmark.circle.fill" : "circle"} />{member.ready ? t.ready : t.notReady}
                    </span>
                  </> : <small>{t.free}</small>}
                </li>;
              })}
            </ol>
          </section>
        ))}
      </div>
    </DSPanel>
  );
}

function DurationField({ phase, seconds, send }: { phase: Phase; seconds: number; send: Send }) {
  const [draft, setDraft] = useState(String(seconds));
  const valid = /^\d{1,3}$/.test(draft) && Number(draft) > 0;
  const hint = useId();
  return (
    <div className="pr-value-block">
      <div className="pr-value">
        <input aria-label={t[phase] + " · " + t.field + " (" + t.seconds + ")"} className="ds-input pr-number"
          type="number" inputMode="numeric" min="1" max="999" step="1"
          value={draft} aria-invalid={!valid} aria-describedby={!valid ? hint : undefined}
          onChange={event => {
            const value = event.target.value;
            setDraft(value);
            if (/^\d{1,3}$/.test(value)) send({ type: "duration", phase, seconds: Number(value) });
          }}
          onBlur={() => setDraft(String(seconds))}
          onKeyDown={event => { if (event.key === "Enter") event.currentTarget.blur(); }} />
        <small>{t.seconds}</small>
      </div>
      {!valid && <small id={hint}>{t.range}</small>}
    </div>
  );
}

function Schedule({ room, send }: RoomProps) {
  const total = phases.reduce((sum, phase) => sum + room.durations[phase], 0);
  return (
    <DSPanel title={t.schedule} trailing={<small>{t.total} <b className="pr-digits">{clock(total)}</b></small>}>
      <div className="pr-schedule">
        {phases.map(phase => (
          <div key={phase} className="pr-schedule-row">
            <span>{t[phase]}</span>
            {canEdit(room, phase)
              ? <DurationField phase={phase} seconds={room.durations[phase]} send={send} />
              : <div className="pr-value"><small>{t.readOnly}</small><b>{room.durations[phase]}</b><small>{t.seconds}</small></div>}
          </div>
        ))}
      </div>
    </DSPanel>
  );
}

function Permissions({ room, send }: RoomProps) {
  return (
    <DSPanel title={t.permissions}>
      <table className="pr-permissions" aria-label={t.permissions}>
        <thead><tr><th scope="col">{t.stationColumn}</th>{phases.map(phase => <th scope="col" key={phase}>{t[phase]}</th>)}</tr></thead>
        <tbody>{room.members.filter(member => member.id !== hostId).map(member => (
          <tr key={member.id}>
            <th scope="row">{member.id}</th>
            {phases.map(phase => <td key={phase}>
              <label><input type="checkbox" checked={member.permissions.includes(phase)}
                aria-label={[t.permissions, member.id, t[phase]].join(" · ")}
                onChange={event => send({ type: "permission", id: member.id, phase, allowed: event.target.checked })} /></label>
            </td>)}
          </tr>
        ))}</tbody>
      </table>
    </DSPanel>
  );
}

function MatchView({ room, send }: RoomProps) {
  const live = room.stage === "running";
  return <>
    <section className={'pr-match' + (live ? "" : " pr-ended")}>
      {live ? <>
        <div className="pr-match-head">
          <div><small>{t.running}</small><h2>{t[room.phase]}</h2></div>
          <div role="status" className="pr-clock"><small>{t.remaining}</small><strong>{clock(room.durations[room.phase])}</strong></div>
        </div>
        <ol className="pr-timeline" aria-label={t.schedule}>
          {phases.map(phase => <li key={phase} aria-current={phase === room.phase ? "step" : undefined}
            className={phases.indexOf(phase) < phases.indexOf(room.phase) ? "pr-past" : ""}>
            <span>{t[phase]}</span><b>{clock(room.durations[phase])}</b>
          </li>)}
        </ol>
        <div className="pr-match-foot">
          <small>{t.manual}</small>
          <div className="pr-actions">
            {room.phase !== "teleop" && <DSButton onClick={() => send({ type: "finish" })}>{t.finish}</DSButton>}
            <DSButton color="accent" prominent onClick={() => send({ type: "advance" })}>{room.phase === "teleop" ? t.finish : t.next}</DSButton>
          </div>
        </div>
      </> : <>
        <div className="pr-finish-icon"><Icon name="flag" /></div>
        <div><h2>{t.finished}</h2><small>{t.againHint}</small></div>
        <DSButton color="accent" prominent onClick={() => send({ type: "lobby" })}>{t.again}</DSButton>
      </>}
    </section>
    <DSPanel title={t.participants} trailing={<b className="pr-digits">{room.lineup.length} DS</b>}>
      <ul className="pr-lineup">{room.lineup.map(member => (
        <li key={member.id}>
          <span className={'pr-seat-label ' + (member.station.startsWith("R") ? "pr-red" : "pr-blue")}>{stationName(member.station)}</span>
          <MemberName member={member} localId={room.localId} />
        </li>
      ))}</ul>
    </DSPanel>
  </>;
}
