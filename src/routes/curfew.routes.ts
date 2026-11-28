import type { FastifyInstance } from "fastify";
import type { ScheduleRepository } from "../db/repositories/schedule.repository.js";
import type { CatRepository } from "../db/repositories/cat.repository.js";
import type { Scheduler } from "../services/scheduler.js";
import type { ScheduleRow } from "../db/repositories/schedule.repository.js";

interface CurfewDeps {
  schedules: ScheduleRepository;
  cats: CatRepository;
  scheduler: Scheduler;
}

const TIME_REGEX = /^([01]\d|2[0-3]):[0-5]\d$/;
const VALID_DAYS = [0, 1, 2, 3, 4, 5, 6];

function validateScheduleBody(
  body: Record<string, unknown>
): string | null {
  if (body.lock_time && !TIME_REGEX.test(body.lock_time as string)) {
    return "lock_time must be HH:MM format";
  }
  if (body.unlock_time && !TIME_REGEX.test(body.unlock_time as string)) {
    return "unlock_time must be HH:MM format";
  }
  if (
    body.lock_offset_min !== undefined &&
    (!Number.isInteger(body.lock_offset_min) ||
      Math.abs(body.lock_offset_min as number) > 180)
  ) {
    return "lock_offset_min must be a whole number of minutes between -180 and 180";
  }
  if (body.mode !== undefined && body.mode !== "curfew" && body.mode !== "out") {
    return "mode must be 'curfew' or 'out'";
  }
  if (body.days_of_week) {
    const days = body.days_of_week as number[];
    if (!Array.isArray(days) || !days.every((d) => VALID_DAYS.includes(d))) {
      return "days_of_week must be array of 0-6 (Sun-Sat)";
    }
  }
  return null;
}

function toApi(s: ScheduleRow) {
  return {
    ...s,
    days_of_week: JSON.parse(s.days_of_week),
    enabled: !!s.enabled,
    lock_at_sunset: !!s.lock_at_sunset,
  };
}

export function curfewRoutes(fastify: FastifyInstance, deps: CurfewDeps): void {
  const { schedules, cats, scheduler } = deps;

  fastify.get("/api/curfew", async () => {
    return schedules.getAll().map(toApi);
  });

  // Create a schedule. `cat_ids` creates the same schedule for several cats
  // (one schedule row per cat, each edited/toggled on its own); the older
  // single `cat_id` form still works and returns one object.
  fastify.post<{
    Body: {
      cat_id?: number;
      cat_ids?: number[];
      name: string;
      days_of_week: number[];
      lock_time?: string;
      unlock_time: string;
      lock_at_sunset?: boolean;
      lock_offset_min?: number;
      mode?: "curfew" | "out";
    };
  }>("/api/curfew", async (request, reply) => {
    const body = request.body;
    const multi = Array.isArray(body.cat_ids);
    const catIds = multi
      ? [...new Set(body.cat_ids)]
      : body.cat_id
        ? [body.cat_id]
        : [];

    if (catIds.length === 0 || !body.name || !body.unlock_time || (!body.lock_time && !body.lock_at_sunset)) {
      return reply.status(400).send({
        error: "cat_id (or cat_ids), name, unlock_time and lock_time (or lock_at_sunset) are required",
      });
    }
    if (!catIds.every((id) => Number.isInteger(id))) {
      return reply.status(400).send({ error: "cat_ids must be an array of cat ids" });
    }

    // All-or-nothing: check every cat before creating anything
    const missing = catIds.filter((id) => !cats.getById(id));
    if (missing.length > 0) {
      return reply.status(404).send({ error: `Cat not found: ${missing.join(", ")}` });
    }

    const validationError = validateScheduleBody(body as Record<string, unknown>);
    if (validationError) {
      return reply.status(400).send({ error: validationError });
    }

    const createdIds: number[] = [];
    for (const catId of catIds) {
      const created = schedules.create({
        cat_id: catId,
        name: body.name,
        days_of_week: body.days_of_week || [0, 1, 2, 3, 4, 5, 6],
        // Placeholder until the sunset refresh below fills in today's time
        lock_time: body.lock_time || "20:00",
        unlock_time: body.unlock_time,
        lock_at_sunset: !!body.lock_at_sunset,
        lock_offset_min: body.lock_offset_min ?? 0,
        mode: body.mode ?? "curfew",
      });
      scheduler.refreshSunsetTimes(created.id);
      scheduler.createJobs(created.id);
      createdIds.push(created.id);
    }
    for (const catId of catIds) {
      await scheduler.applyCat(catId);
    }

    const result = createdIds.map((id) => toApi(schedules.getById(id)!));
    return reply.status(201).send(multi ? result : result[0]);
  });

  fastify.put<{
    Params: { id: string };
    Body: {
      name?: string;
      days_of_week?: number[];
      lock_time?: string;
      unlock_time?: string;
      lock_at_sunset?: boolean;
      lock_offset_min?: number;
      mode?: "curfew" | "out";
    };
  }>("/api/curfew/:id", async (request, reply) => {
    const id = Number(request.params.id);
    const body = { ...request.body };
    // An explicit lock_time without lock_at_sunset means "fixed time from now on"
    if (body.lock_time !== undefined && body.lock_at_sunset === undefined) {
      body.lock_at_sunset = false;
    }
    if (body.lock_at_sunset) delete body.lock_time;

    const validationError = validateScheduleBody(body as Record<string, unknown>);
    if (validationError) {
      return reply.status(400).send({ error: validationError });
    }

    const updated = schedules.update(id, body);
    if (!updated) {
      return reply.status(404).send({ error: "Schedule not found" });
    }

    scheduler.refreshSunsetTimes(id);
    scheduler.createJobs(id);
    await scheduler.applyCat(updated.cat_id);

    return toApi(schedules.getById(id)!);
  });

  fastify.delete<{ Params: { id: string } }>(
    "/api/curfew/:id",
    async (request, reply) => {
      const id = Number(request.params.id);
      scheduler.stopJobs(id);
      const deleted = schedules.delete(id);
      if (!deleted) {
        return reply.status(404).send({ error: "Schedule not found" });
      }
      return { status: "deleted", id };
    }
  );

  fastify.post<{ Params: { id: string } }>(
    "/api/curfew/:id/toggle",
    async (request, reply) => {
      const id = Number(request.params.id);
      const toggled = schedules.toggle(id);
      if (!toggled) {
        return reply.status(404).send({ error: "Schedule not found" });
      }

      if (toggled.enabled) {
        scheduler.createJobs(id);
      } else {
        scheduler.stopJobs(id);
      }
      // Disabling the last schedule leaves the cat as it is (indoor-only =
      // schedule disabled + curfew active)
      await scheduler.applyCat(toggled.cat_id);

      return toApi(toggled);
    }
  );
}
